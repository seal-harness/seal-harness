{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Gateway.TranscriptSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Map.Strict qualified as Map
import Data.Maybe (isJust, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Vector qualified as V
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime, getCurrentTime)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths (SealPaths (..), sessionDir)
import Seal.Core.Types (ModelId (..), SessionId, ToolCallId (..), mkSessionId)
import Seal.Gateway.Transcript
  ( TranscriptSource (..)
  , TranscriptTimings (..)
  , readTranscriptEntries, readTranscriptEntriesTimed, ReadLimit (..)
  , ttEntryCount
  , reconEntryToFrontend
  , reconEntriesToFrontend
  , teLineToFrontend
  , convLineToFrontend
  , renderServerTiming
  , trailingConvEntries
  , firstUserMessageSnippetFast
 , readTranscriptEntriesLimited
 , setEncodeMs
 , sessionEntryFactsFast
 , SessionEntryFacts (..)
  )
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine)
import Seal.Transcript.ConvIndex (buildIndex)
import Seal.Transcript.Entries qualified as Entries
import Seal.Transcript.ToolTally (ToolTally (..), withTally)
import Seal.Transcript.Types (Direction (..), TranscriptEntry (..))
import Seal.Transcript.Reconstruct (reconstruct)
import Seal.Handles.Transcript (recordSessionNoticeEntry, withIndexedTranscript)
import Seal.Transcript.Entries
  (EntryRecord (..), EntryKind (..), encodeEntryRecordRaw)

import Seal.Providers.Class (ContentBlock (..), Message, ToolResultPart (..), pattern Message, Role (..), Usage (..))
import Seal.Providers.Class qualified as PC (pattern Message, Role (..))

sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 7 21) (secondsToDiffTime 0)

mkHarnessTe :: Value -> TranscriptEntry
mkHarnessTe payload = TranscriptEntry
  { teId = ""
  , teTimestamp = sampleTime
  , teModel = Nothing
  , teDirection = Request
  , tePayload = payload
  , teDurationMs = Nothing
  , teCorrelation = Nothing
  , teConvLen = Nothing
  , teMeta = Map.empty
  }

skillLoadPayload :: Value
skillLoadPayload = object
  [ "messages" .= ([] :: [Value])
  , "harness"  .= Null
  , "op"       .= object [ "name" .= String "SKILL_LOAD"
                         , "input" .= object ["id" .= String "greet"]
                         ]
  ]

setupRepoPayload :: Value
setupRepoPayload = object
  [ "messages" .= ([] :: [Value])
  , "harness"  .= Null
  , "op"       .= object [ "name" .= String "SETUP_REPO" ]
  , "input"    .= object ["url" .= String "git@github.com:seal-harness/seal-harness.git"]
  , "result"   .= object ["status" .= String "cloned", "target" .= String "/path/to/workdir"]
  ]

turnFailurePayload :: Value
turnFailurePayload = object
  [ "messages" .= ([] :: [Value])
  , "harness"  .= String "turn-failure"
  , "op"       .= Null
  , "failure"  .= object
      [ "headline" .= String "invalid UTF-8 in tool output"
      , "cause"    .= String "unicode"
      , "ref"      .= String "1a2b3c4d"
      ]
  ]

shellExecPayload :: Value
shellExecPayload = object
  [ "messages" .= ([] :: [Value])
  , "harness"  .= Null
  , "op"       .= object [ "name" .= String "SHELL_EXEC" ]
  ]

askHumanPayload :: Value
askHumanPayload = object
  [ "messages" .= ([] :: [Value])
  , "harness"  .= Null
  , "op"       .= object [ "name" .= String "ASK_HUMAN" ]
  , "input"    .= object ["question" .= String "What is the vault key?"]
  ]

approvalPayload :: Value
approvalPayload = object
  [ "messages"  .= ([] :: [Value])
  , "harness"   .= Null
  , "op"        .= object [ "name" .= String "SHELL_EXEC" ]
  , "approval"  .= object [ "scope" .= String "once" ]
  ]

shellExecMachinePayload :: Text -> Text -> Value
shellExecMachinePayload machine callId = object
  [ "messages" .= ([] :: [Value])
  , "harness"  .= Null
  , "op"       .= object [ "name" .= String "SHELL_EXEC" ]
  , "machine"  .= String machine
  , "callId"   .= String callId
  ]

requestPayloadFor :: [Text] -> Value
requestPayloadFor ids = object
  [ "messages" .= [ object
      [ "role"    .= String "User"
      , "content" .= [ object
          [ "tag"   .= String "CbToolResult"
          , "forId" .= String i
          , "parts" .= [ object [ "tag" .= String "TrpText"
                                , "contents" .= String "ok" ] ]
          , "isError" .= False
          ]
        | i <- ids ] ] ]
  , "tools" .= ([] :: [Value])
  ]

mkTe :: Direction -> Value -> TranscriptEntry
mkTe dir payload = (mkHarnessTe payload) { teDirection = dir }

machinesOf :: A.Value -> Maybe Value
machinesOf = getTopField "machines"

fateOf :: Text -> A.Value -> Maybe (Text, Bool)
fateOf cid v = case machinesOf v of
  Just (A.Object m) -> case KeyMap.lookup (Key.fromText cid) m of
    Just (A.Object f) -> do
      n <- case KeyMap.lookup (Key.fromText "name") f of
        Just (String t) -> Just t
        _               -> Nothing
      r <- case KeyMap.lookup (Key.fromText "ran") f of
        Just (Bool b) -> Just b
        _             -> Nothing
      pure (n, r)
    _ -> Nothing
  _ -> Nothing

getDir :: A.Value -> Maybe Value
getDir (A.Object o) = KeyMap.lookup (Key.fromText "direction") o
getDir _ = Nothing

getPayloadField :: String -> A.Value -> Maybe Value
getPayloadField k (A.Object o) =
  case KeyMap.lookup (Key.fromText "payload") o of
    Just (A.Object po) -> KeyMap.lookup (Key.fromString k) po
    _ -> Nothing
getPayloadField _ _ = Nothing

getTopField :: String -> A.Value -> Maybe Value
getTopField k (A.Object o) = KeyMap.lookup (Key.fromString k) o
getTopField _ _ = Nothing

spec :: Spec
spec = describe "Seal.Gateway.Transcript.reconEntryToFrontend" $ do
  -- The branch anchor must reach the WIRE. These three render paths each
  -- hand-build the frontend JSON object field-by-field (they do not
  -- serialize TranscriptEntry), so adding the field to the record alone
  -- leaves it off the wire: the branch button then renders nowhere, and
  -- the failure is invisible to tests that only inspect TranscriptEntry.
  -- Turn-failure entries must survive FOUR gates before they reach the UI
  -- (design §3.2). This test exists because each gate can silently swallow
  -- the entry, and a test that only checks one of them passes while the row
  -- renders blank:
  --   1. 'harnessPayload' must project @failure@ out of erMeta
  --   2. 'reconEntryToFrontend' must not filter it out (no @op@ key)
  --   3. the frontend keys on @payload.failure@, NOT on @harness@ (which
  --      'reconEntryToFrontend' hardcodes to null)
  --   4. 'rewritePayload' must pass @failure@ through
  describe "turn-failure entry survives all four wire gates" $ do
    it "surfaces with its failure payload intact" $ do
      let te = mkHarnessTe turnFailurePayload
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure
          "turn-failure entry was dropped -- gate 2 (the harness filter) is closed"
        Just v -> do
          let payload = getTopField "payload" v
          payload `shouldSatisfy` \case
            Just (Object o) -> KeyMap.member (Key.fromText "failure") o
            _               -> False
          -- gate 3: recognition must not depend on `harness`, which is null
          getTopField "harness" v `shouldBe` Just Null

    it "is NOT dropped even though it has no op key and no approval" $ do
      let te = mkHarnessTe turnFailurePayload
      reconEntryToFrontend 0 te `shouldSatisfy` isJust

  describe "a session-notice written by recordSessionNoticeEntry reaches the frontend" $ do
    it "write -> fresh readTranscriptEntries -> sessionNotice payload" $ do
      dir <- withSystemTempDirectory "seal-notice-e2e" pure
      let paths = SealPaths dir (dir </> "config") (dir </> "state") (dir </> "keys") (dir </> "cache")
          sid = case mkSessionId "notice-sid" of Right s -> s; Left _ -> error "bad sid"
          sdir = dir </> "state" </> "sessions" </> "notice-sid"
      createDirectoryIfMissing True sdir
      withIndexedTranscript sdir $ \h ->
        recordSessionNoticeEntry h "Request not sent: no choice was made."
      frontend <- readTranscriptEntries paths "test-model" "2026-01-01T00:00:00.000Z" sid
      let notices = [ s | v <- frontend
                        , Just (String s) <- [getPayloadField "sessionNotice" v] ]
      notices `shouldBe` ["Request not sent: no choice was made."]

  describe "session-notice entry survives all four wire gates" $ do
    it "surfaces with its sessionNotice payload and raw intact" $ do
      let notice = String "Request not sent: dropping older messages was not approved."
          te = mkHarnessTe (object
            [ "messages" .= ([] :: [Value])
            , "harness" .= String "session-notice"
            , "op" .= Null
            , "sessionNotice" .= notice
            ])
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure "session-notice entry was dropped"
        Just v -> do
          getPayloadField "sessionNotice" v `shouldBe` Just notice
          let rawVal = getTopField "raw" v
          rawVal `shouldSatisfy` \case
            Just (String raw) -> "sessionNotice" `T.isInfixOf` raw
            _ -> False

  describe "model-change note" $
    it "surfaces with the new provider and model" $ do
      let change = object ["provider" .= String "ollama", "model" .= String "fake:latest"]
          te = mkHarnessTe (object
            [ "messages" .= ([] :: [Value])
            , "harness" .= String "model-change"
            , "op" .= Null
            , "modelChange" .= change
            ])
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure "the model-change note was dropped"
        Just v -> getPayloadField "modelChange" v `shouldBe` Just change

  describe "stop note" $
    it "surfaces with what was stopped" $ do
      let stopped = object ["cancelledRuns" .= (2 :: Int)]
          te = mkHarnessTe (object
            [ "messages" .= ([] :: [Value])
            , "harness" .= String "stop"
            , "op" .= Null
            , "stopNote" .= stopped
            ])
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure "the stop note was dropped"
        Just v -> getPayloadField "stopNote" v `shouldBe` Just stopped

  describe "branch anchor (convLen) on the wire" $ do
    it "reconEntryToFrontend emits convLen from teConvLen" $ do
      let te = (mkHarnessTe skillLoadPayload) { teConvLen = Just 7 }
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure "expected Just"
        Just v  -> getTopField "convLen" v `shouldBe` Just (Number 7)

    it "reconEntryToFrontend emits null convLen when the entry has no anchor" $ do
      let te = (mkHarnessTe skillLoadPayload) { teConvLen = Nothing }
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure "expected Just"
        Just v  -> getTopField "convLen" v `shouldBe` Just Null

    it "convLineToFrontend emits convLen = lineIndex + 1" $ do
      let rawLine = A.object
            [ "role"    .= ("user" :: String)
            , "content" .= ([] :: [A.Value])
            ]
      getTopField "convLen" (convLineToFrontend "llama3" [] "ts" 4 rawLine)
        `shouldBe` Just (Number 5)

  describe "userId in frontend entries" $ do
    it "reconEntryToFrontend emits teMeta.userId and teMeta.channel" $ do
      let te = (mkHarnessTe skillLoadPayload)
            { teMeta = Map.fromList
                [ ("channel", String "telegram")
                , ("userId", String "12345") ] }
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure "expected Just"
        Just v -> do
          getTopField "userId" v `shouldBe` Just (String "12345")
          getTopField "channel" v `shouldBe` Just (String "telegram")

    it "reconEntryToFrontend emits null userId when the entry carries none" $ do
      let te = (mkHarnessTe skillLoadPayload)
            { teMeta = Map.fromList [("channel", String "telegram")] }
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure "expected Just"
        Just v  -> getTopField "userId" v `shouldBe` Just Null

    it "a tool-call tally in erMeta is not surfaced on the frontend payload" $ do
      -- The tally is a session fact from entries.jsonl; the transcript
      -- viewer's payload must not grow a toolCalls field for it.
      let te = (mkHarnessTe skillLoadPayload)
            { teMeta = withTally (ToolTally 3 1) Map.empty }
      case reconEntryToFrontend 0 te of
        Nothing -> expectationFailure "expected Just"
        Just v  -> do
          getTopField "toolCalls" v `shouldBe` Nothing
          T.pack (show v) `shouldSatisfy` (not . T.isInfixOf "toolCalls")

    it "teLineToFrontend reads meta.userId from a legacy line" $ do
      let raw = A.object
            [ "id"        .= String "e1"
            , "timestamp" .= String "t"
            , "direction" .= String "request"
            , "payload"   .= String "{}"
            , "meta"      .= object
                [ "channel" .= String "telegram"
                , "userId"  .= String "12345" ] ]
      case teLineToFrontend raw of
        A.Object o ->
          KeyMap.lookup (Key.fromText "userId") o `shouldBe` Just (String "12345")
        _ -> expectationFailure "expected an object"

    it "convLineToFrontend emits null userId (conversation-only fallback)" $ do
      let raw = A.object [ "role" .= String "user", "content" .= ([] :: [Value]) ]
          v = convLineToFrontend "m" [] "t" 0 raw
      getTopField "userId" v `shouldBe` Just Null

    it "convLineToFrontend emits the message origin's channel and sender" $ do
      let raw = A.object
            [ "role"    .= String "user"
            , "content" .= [A.object [ "tag" .= String "CbText", "contents" .= String "hi" ]]
            , "origin"  .= A.object
                [ "channel"        .= String "telegram"
                , "userId"         .= String "12345"
                , "conversationId" .= String "tg:12345" ] ]
          v = convLineToFrontend "m" [] "t" 0 raw
      getTopField "channel" v `shouldBe` Just (String "telegram")
      getTopField "userId" v `shouldBe` Just (String "12345")

  it "surfaces a SKILL_LOAD harness entry (whitelisted)" $ do
    let te = mkHarnessTe skillLoadPayload
    case reconEntryToFrontend 0 te of
      Just _  -> pure ()
      Nothing -> expectationFailure "expected Just (SKILL_LOAD entry surfaces), got Nothing"

  it "surfaces a SETUP_REPO harness entry (whitelisted)" $ do
    let te = mkHarnessTe setupRepoPayload
    case reconEntryToFrontend 0 te of
      Just _  -> pure ()
      Nothing -> expectationFailure "expected Just (SETUP_REPO entry surfaces), got Nothing"

  it "drops a SHELL_EXEC harness entry (not whitelisted, no approval)" $ do
    let te = mkHarnessTe shellExecPayload
    reconEntryToFrontend 0 te `shouldBe` Nothing

  it "surfaces an ASK_HUMAN harness entry (whitelisted for cross-channel visibility)" $ do
    let te = mkHarnessTe askHumanPayload
    case reconEntryToFrontend 0 te of
      Just _  -> pure ()
      Nothing -> expectationFailure "expected Just (ASK_HUMAN entry surfaces), got Nothing"

  it "surfaces an approval-bearing harness entry (regression guard)" $ do
    let te = mkHarnessTe approvalPayload
    case reconEntryToFrontend 0 te of
      Just val -> do
        case val of
          Object o ->
            case KeyMap.lookup (Key.fromString "payload") o of
              Just (Object p) -> case KeyMap.lookup (Key.fromString "approval") p of
                Just _  -> pure ()
                Nothing -> expectationFailure "expected 'approval' key in payload object"
              other -> expectationFailure ("expected 'payload' object in frontend entry, got " ++ show other)
          _ -> expectationFailure "expected object value"
      Nothing -> expectationFailure "expected Just (approval entry surfaces), got Nothing"

  describe "model attribution" $ do
    let mkModelTe model = TranscriptEntry
          { teId = "r"
          , teTimestamp = sampleTime
          , teModel = model
          , teDirection = Response
          , tePayload = object
              [ "content" .= ([] :: [Value])
              , "model"   .= ("payload-model" :: Text)
              ]
          , teDurationMs = Nothing
          , teCorrelation = Nothing
          , teConvLen = Nothing
          , teMeta = Map.empty
          }
        frontendField k val = case val of
          Object o -> KeyMap.lookup (Key.fromString k) o
          _        -> Nothing

    it "surfaces the entry's model as the frontend 'model' field" $
      case reconEntryToFrontend 0 (mkModelTe (Just (ModelId "claude-sonnet-4-5"))) of
        Just val -> frontendField "model" val `shouldBe` Just (String "claude-sonnet-4-5")
        Nothing  -> expectationFailure "expected Just (entry surfaces), got Nothing"

    it "surfaces null when the entry carries no model" $
      case reconEntryToFrontend 0 (mkModelTe Nothing) of
        Just val -> frontendField "model" val `shouldBe` Just Null
        Nothing  -> expectationFailure "expected Just (entry surfaces), got Nothing"

  describe "model attribution end to end" $ do
    it "a session's LLM entries carry the model on the wire" $
      withSystemTempDirectory "seal-transcript" $ \dir -> do
        let paths = SealPaths dir (dir </> "config") (dir </> "state")
                               (dir </> "keys") (dir </> "cache")
            sid = case mkSessionId "test-session" of
                    Right s -> s
                    Left _  -> error "bad sid"
            sdir = dir </> "state" </> "sessions" </> "test-session"
            convPath = sdir </> "conversation.jsonl"
            entriesPath = sdir </> "entries.jsonl"
            idxPath = sdir </> "conversation.idx"
            mkEntry kind convLen mEnvelope = Entries.EntryRecord
              { Entries.erId = ""
              , Entries.erTimestamp = sampleTime
              , Entries.erKind = kind
              , Entries.erConvLen = convLen
              , Entries.erEnvelope = mEnvelope
              , Entries.erUsage = Nothing
              , Entries.erStop = Nothing
              , Entries.erDurationMs = Nothing
              , Entries.erHarness = Nothing
              , Entries.erCorrelation = Nothing
              , Entries.erMeta = Map.empty
              }
            entries =
              [ mkEntry Entries.EKRequest 1
                  (Just Entries.emptyEnvelopeDelta
                    { Entries.edModel = Just (ModelId "claude-sonnet-4-5") })
              , mkEntry Entries.EKResponse 2 Nothing
              ]
            convMsgs = [ PC.Message PC.User [CbText "hi"]
                       , PC.Message PC.Assistant [CbText "hello"]
                       ]
        createDirectoryIfMissing True sdir
        BS.writeFile convPath
          (BS.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") convMsgs))
        BS.writeFile entriesPath
          (BS.concat (map (\e -> encodeEntryRecordRaw e <> "\n") entries))
        _ <- buildIndex convPath idxPath
        frontend <- readTranscriptEntries paths "test-model" "2026-01-01T00:00:00.000Z" sid
        let responseModels =
              [ KeyMap.lookup (Key.fromString "model") o
              | Object o <- frontend
              , KeyMap.lookup (Key.fromString "direction") o == Just (String "response")
              ]
        responseModels `shouldBe` [Just (String "claude-sonnet-4-5")]

  describe "tools rewriting in request entries" $ do
    let mkReqTe tools = TranscriptEntry
          { teId = ""
          , teTimestamp = sampleTime
          , teModel = Nothing
          , teDirection = Request
          , tePayload = object
              [ "tools" .= tools
              , "messages" .= ([] :: [Value])
              ]
          , teDurationMs = Nothing
          , teCorrelation = Nothing
          , teConvLen = Nothing
          , teMeta = Map.empty
          }
        frontendTools val = case val of
          Object o -> case KeyMap.lookup (Key.fromString "payload") o of
            Just (Object p) -> KeyMap.lookup (Key.fromString "tools") p
            _ -> Nothing
          _ -> Nothing

    it "includes name + description, strips input_schema (Anthropic shape)" $ do
      let tools = A.Array $ V.fromList
            [ object
                [ "name" .= ("FILE_READ" :: Text)
                , "description" .= ("Read a file from the workspace." :: Text)
                , "input_schema" .= object ["type" .= ("object" :: Text), "properties" .= object []]
                ]
            , object
                [ "name" .= ("SHELL_EXEC" :: Text)
                , "description" .= ("Run a shell command." :: Text)
                , "input_schema" .= object ["type" .= ("object" :: Text)]
                ]
            ]
          te = mkReqTe tools
      case reconEntryToFrontend 0 te of
        Just val -> case frontendTools val of
          Just (A.Array arr) -> do
            V.length arr `shouldBe` 2
            case V.head arr of
              Object o -> do
                KeyMap.lookup (Key.fromString "name") o `shouldBe` Just (String "FILE_READ")
                KeyMap.lookup (Key.fromString "description") o `shouldBe` Just (String "Read a file from the workspace.")
                KeyMap.member (Key.fromString "input_schema") o `shouldBe` False
              _ -> expectationFailure "expected tool object"
          other -> expectationFailure ("expected tools array, got " ++ show other)
        Nothing -> expectationFailure "expected Just (request entry surfaces), got Nothing"

    it "raw view preserves input_schema (Anthropic shape)" $ do
      let tools = A.Array $ V.fromList
            [ object
                [ "name" .= ("FILE_READ" :: Text)
                , "description" .= ("Read a file from the workspace." :: Text)
                , "input_schema" .= object ["type" .= ("object" :: Text), "properties" .= object []]
                ]
            ]
          te = mkReqTe tools
      case reconEntryToFrontend 0 te of
        Just val -> case val of
          Object o -> case KeyMap.lookup (Key.fromString "raw") o of
            Just (String rawTxt) -> case A.decodeStrict (BC.pack (T.unpack rawTxt)) of
              Just (Object ro) -> case KeyMap.lookup (Key.fromString "tools") ro of
                Just (A.Array rarr) -> case V.head rarr of
                  Object rt -> KeyMap.member (Key.fromString "input_schema") rt `shouldBe` True
                  _ -> expectationFailure "expected raw tool object"
                other -> expectationFailure ("expected raw tools array, got " ++ show other)
              _ -> expectationFailure "expected raw JSON to decode to an object"
            other -> expectationFailure ("expected raw string, got " ++ show other)
          _ -> expectationFailure "expected object value"
        Nothing -> expectationFailure "expected Just (request entry surfaces), got Nothing"

    it "includes name + description from Ollama function wrapper shape" $ do
      let tools = A.Array $ V.fromList
            [ object
                [ "type" .= ("function" :: Text)
                , "function" .= object
                    [ "name" .= ("WEB_SEARCH" :: Text)
                    , "description" .= ("Search the web." :: Text)
                    , "parameters" .= object ["type" .= ("object" :: Text)]
                    ]
                ]
            ]
          te = mkReqTe tools
      case reconEntryToFrontend 0 te of
        Just val -> case frontendTools val of
          Just (A.Array arr) -> do
            V.length arr `shouldBe` 1
            case V.head arr of
              Object o -> do
                KeyMap.lookup (Key.fromString "name") o `shouldBe` Just (String "WEB_SEARCH")
                KeyMap.lookup (Key.fromString "description") o `shouldBe` Just (String "Search the web.")
                KeyMap.member (Key.fromString "parameters") o `shouldBe` False
                KeyMap.member (Key.fromString "function") o `shouldBe` False
              _ -> expectationFailure "expected tool object"
          other -> expectationFailure ("expected tools array, got " ++ show other)
        Nothing -> expectationFailure "expected Just (request entry surfaces), got Nothing"

  describe "Seal.Gateway.Transcript.trailingConvEntries" $ do
    let convLine roleText blocks =
          A.object [ "role" A..= (roleText :: Text)
                   , "content" A..= map blkToJson blocks
                   ]
        blkToJson (CbText t) = A.object ["tag" A..= ("CbText" :: Text), "contents" A..= t]
        blkToJson (CbToolUse cid name inp) =
          A.object [ "tag"      A..= ("CbToolUse" :: Text)
                   , "id"       A..= cid
                   , "name"     A..= name
                   , "input"    A..= inp
                   ]
        blkToJson _ = A.object ["tag" A..= ("CbText" :: Text), "contents" A..= ("?" :: Text)]

    it "returns empty when all conversation messages are covered by entries" $ do
      let msgs = [ convLine "User" [CbText "hi"]
                 , convLine "Assistant" [CbText "hello"]
                 ]
      trailingConvEntries "model-x" "2026-01-01T00:00:00.000Z" 2 msgs
        `shouldBe` []

    it "synthesizes frontend entries for trailing conversation messages" $ do
      let msgs = [ convLine "User"      [CbText "hi"]
                 , convLine "Assistant" [CbText "hello"]
                 , convLine "User"      [CbText "what is 2+2?"]
                 , convLine "Assistant" [CbText "it's 4"]
                 ]
          result = trailingConvEntries "model-x" "2026-01-01T00:00:00.000Z" 2 msgs
      length result `shouldBe` 2
      case result of
        [e1, e2] -> do
          getDir e1 `shouldBe` Just (String "request")
          getDir e2 `shouldBe` Just (String "response")
          case getPayloadField "content" e2 of
            Just (A.Array arr) -> length arr `shouldBe` 1
            other -> expectationFailure ("expected content array, got " ++ show other)
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

    it "handles maxConvLen=0 (entries cover nothing)" $ do
      let msgs = [ convLine "User" [CbText "hi"]
                 , convLine "Assistant" [CbText "hello"]
                 ]
          result = trailingConvEntries "model-x" "2026-01-01T00:00:00.000Z" 0 msgs
      length result `shouldBe` 2

  describe "readTranscriptEntriesTimed trailing entries with limit" $ do
    let mkPaths root = SealPaths root (root </> "config") (root </> "state") (root </> "keys") (root </> "cache")
        mkSid = case mkSessionId "test-session" of Right s -> s; Left _ -> error "bad sid"
        setupSession :: Int -> Int -> IO SealPaths
        setupSession entryCount trailingCount = do
          dir <- withSystemTempDirectory "seal-transcript" pure
          let paths = mkPaths dir
              sdir = dir </> "state" </> "sessions" </> "test-session"
              convPath = sdir </> "conversation.jsonl"
              entriesPath = sdir </> "entries.jsonl"
              idxPath = sdir </> "conversation.idx"
              totalLines = entryCount + trailingCount
          let convMsgs = [ PC.Message (if even i then PC.User else PC.Assistant) [CbText (T.pack ("msg-" <> show i))]
                         | i <- [0 .. totalLines - 1] ]
              convBs = BS.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") convMsgs)
          createDirectoryIfMissing True sdir
          BS.writeFile convPath convBs
          now <- getCurrentTime
          let entries = [ Entries.EntryRecord
                          { Entries.erId = ""
                          , Entries.erTimestamp = now
                          , Entries.erKind = Entries.EKRequest
                          , Entries.erConvLen = i + 1
                          , Entries.erEnvelope = Just Entries.emptyEnvelopeDelta
                          , Entries.erUsage = Nothing
                          , Entries.erStop = Nothing
                          , Entries.erDurationMs = Nothing
                          , Entries.erHarness = Nothing
                          , Entries.erCorrelation = Nothing
                          , Entries.erMeta = Map.empty
                          }
                        | i <- [0 .. entryCount - 1] ]
              entriesBs = BS.concat (map (\e -> encodeEntryRecordRaw e <> "\n") entries)
          BS.writeFile entriesPath entriesBs
          _ <- buildIndex convPath idxPath
          pure paths

    it "returns trailing entries even when limit is fully consumed by reconstructed entries" $ do
      paths <- setupSession 10 20
      (frontend, tt) <- readTranscriptEntriesTimed paths "test-model" "2026-01-01T00:00:00.000Z" mkSid (ReadLastN 10)
      length frontend `shouldSatisfy` (>= 5)
      ttEntryCount tt `shouldBe` 10 + 20

    it "returns all trailing entries when no limit is set" $ do
      paths <- setupSession 5 10
      (frontend, tt) <- readTranscriptEntriesTimed paths "test-model" "2026-01-01T00:00:00.000Z" mkSid ReadAll
      length frontend `shouldSatisfy` (>= 10)
      ttEntryCount tt `shouldBe` 5 + 10

    it "returns only trailing entries when entries.jsonl is empty" $ do
      paths <- setupSession 0 5
      (frontend, _tt) <- readTranscriptEntriesTimed paths "test-model" "2026-01-01T00:00:00.000Z" mkSid (ReadLastN 10)
      length frontend `shouldBe` 5

  describe "readTranscriptEntriesTimed ReadFirstN" $ do
    let mkPaths root = SealPaths root (root </> "config") (root </> "state") (root </> "keys") (root </> "cache")
        mkSid = case mkSessionId "test-session" of Right s -> s; Left _ -> error "bad sid"
        setupSession' :: Int -> Int -> IO SealPaths
        setupSession' entryCount trailingCount = do
          dir <- withSystemTempDirectory "seal-transcript" pure
          let paths = mkPaths dir
              sdir = dir </> "state" </> "sessions" </> "test-session"
              convPath = sdir </> "conversation.jsonl"
              entriesPath = sdir </> "entries.jsonl"
              idxPath = sdir </> "conversation.idx"
              totalLines = entryCount + trailingCount
          let convMsgs = [ PC.Message (if even i then PC.User else PC.Assistant) [CbText (T.pack ("msg-" <> show i))]
                         | i <- [0 .. totalLines - 1] ]
              convBs = BS.concat (map (\m -> encodeConvLine (ConvLine m) <> "\n") convMsgs)
          createDirectoryIfMissing True sdir
          BS.writeFile convPath convBs
          now <- getCurrentTime
          let entries = [ Entries.EntryRecord
                          { Entries.erId = ""
                          , Entries.erTimestamp = now
                          , Entries.erKind = Entries.EKRequest
                          , Entries.erConvLen = i + 1
                          , Entries.erEnvelope = Just Entries.emptyEnvelopeDelta
                          , Entries.erUsage = Nothing
                          , Entries.erStop = Nothing
                          , Entries.erDurationMs = Nothing
                          , Entries.erHarness = Nothing
                          , Entries.erCorrelation = Nothing
                          , Entries.erMeta = Map.empty
                          }
                        | i <- [0 .. entryCount - 1] ]
              entriesBs = BS.concat (map (\e -> encodeEntryRecordRaw e <> "\n") entries)
          BS.writeFile entriesPath entriesBs
          _ <- buildIndex convPath idxPath
          pure paths

    it "ReadFirstN returns only the first N entries, not all" $ do
      paths <- setupSession' 10 20
      (frontend, tt) <- readTranscriptEntriesTimed paths "test-model" "2026-01-01T00:00:00.000Z" mkSid (ReadFirstN 5)
      length frontend `shouldSatisfy` (<= 5)
      ttEntryCount tt `shouldBe` 10 + 20

    it "ReadFirstN returns fewer entries than ReadLastN for large trailing" $ do
      paths <- setupSession' 5 100
      (frontend, tt) <- readTranscriptEntriesTimed paths "test-model" "2026-01-01T00:00:00.000Z" mkSid (ReadFirstN 10)
      length frontend `shouldSatisfy` (<= 10)
      ttEntryCount tt `shouldBe` 5 + 100

    it "ReadFirstN with 0 entries returns first trailing lines" $ do
      paths <- setupSession' 0 10
      (frontend, _tt) <- readTranscriptEntriesTimed paths "test-model" "2026-01-01T00:00:00.000Z" mkSid (ReadFirstN 5)
      length frontend `shouldBe` 5

    it "ReadFirstN with limit > entry count reads entries + trailing fill" $ do
      paths <- setupSession' 3 20
      (frontend, _tt) <- readTranscriptEntriesTimed paths "test-model" "2026-01-01T00:00:00.000Z" mkSid (ReadFirstN 10)
      length frontend `shouldSatisfy` (<= 10)

  describe "Seal.Gateway.Transcript.renderServerTiming" $ do
    let sampleTt = TranscriptTimings
          { ttSource        = TSConvEntries
          , ttEntryCount    = 127
          , ttFileReadMs    = 3
          , ttParseMs       = 18
          , ttReconstructMs = 12
          , ttRewriteMs     = 0
          , ttEncodeMs      = 8
          , ttTotalMs       = 42
          }

    it "emits a `tt` token with the total duration" $ do
      renderServerTiming sampleTt `shouldSatisfy` BC.isInfixOf "tt;dur=42;desc=\"total\""

    it "emits one token per measured phase" $ do
      let h = renderServerTiming sampleTt
      h `shouldSatisfy` BC.isInfixOf "fr;dur=3;desc=\"file-read\""
      h `shouldSatisfy` BC.isInfixOf "pr;dur=18;desc=\"parse\""
      h `shouldSatisfy` BC.isInfixOf "rc;dur=12;desc=\"reconstruct\""
      h `shouldSatisfy` BC.isInfixOf "en;dur=8;desc=\"encode\""

    it "names the transcript source in a `src` desc token" $ do
      renderServerTiming sampleTt
        `shouldSatisfy` BC.isInfixOf "src;desc=\"conv+entries\""

    it "names legacy / conv-only / missing sources distinctly" $ do
      let legacy = sampleTt { ttSource = TSLegacy }
          convOnly = sampleTt { ttSource = TSConvOnly }
          missing = sampleTt { ttSource = TSMissing }
      renderServerTiming legacy    `shouldSatisfy` BC.isInfixOf "src;desc=\"legacy\""
      renderServerTiming convOnly  `shouldSatisfy` BC.isInfixOf "src;desc=\"conv-only\""
      renderServerTiming missing   `shouldSatisfy` BC.isInfixOf "src;desc=\"missing\""

    it "includes the entry count in an `n` desc token" $ do
      renderServerTiming sampleTt `shouldSatisfy` BC.isInfixOf "n;desc=\"127\""

    it "emits zero-duration phases for paths that did not run" $ do
      let legacyTt = TranscriptTimings
            { ttSource        = TSLegacy
            , ttEntryCount    = 5
            , ttFileReadMs    = 1
            , ttParseMs       = 2
            , ttReconstructMs = 0
            , ttRewriteMs     = 1
            , ttEncodeMs      = 0
            , ttTotalMs       = 4
            }
      renderServerTiming legacyTt `shouldSatisfy` BC.isInfixOf "rc;dur=0;desc=\"reconstruct\""

    it "emits all-zero durations for the missing-source case" $ do
      let missingTt = TranscriptTimings
            { ttSource        = TSMissing
            , ttEntryCount    = 0
            , ttFileReadMs    = 0
            , ttParseMs       = 0
            , ttReconstructMs = 0
            , ttRewriteMs     = 0
            , ttEncodeMs      = 0
            , ttTotalMs       = 0
            }
      let h = renderServerTiming missingTt
      BC.split ',' h `shouldSatisfy` (\parts -> length parts == 8)
      h `shouldSatisfy` BC.isInfixOf "tt;dur=0;desc=\"total\""
      h `shouldSatisfy` BC.isInfixOf "en;dur=0;desc=\"encode\""
      h `shouldSatisfy` BC.isInfixOf "src;desc=\"missing\""
      h `shouldSatisfy` BC.isInfixOf "n;desc=\"0\""

    it "setEncodeMs sets the encode phase and bumps the total" $ do
      let tt0 = sampleTt { ttEncodeMs = 0, ttTotalMs = 30 }
          tt1 = setEncodeMs 12 50 tt0
      ttEncodeMs tt1 `shouldBe` 12
      ttTotalMs tt1 `shouldBe` 50
      ttFileReadMs tt1 `shouldBe` ttFileReadMs tt0
      ttSource tt1 `shouldBe` ttSource tt0

  describe "Seal.Gateway.Transcript.firstUserMessageSnippetFast" $ do
    let fakePaths stateDir =
          SealPaths { spHome = "", spState = stateDir, spConfig = ""
                    , spKeys = "", spCache = "" }
        convLine :: Message -> BL.ByteString
        convLine m = A.encode m <> "\n"
        testSid = case mkSessionId "20260701-120000-042" of
          Right s -> s
          Left e  -> error ("invalid sid: " ++ show e)

    it "returns the first user message snippet from conversation.jsonl" $
      withSystemTempDirectory "seal-transcript" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        let conv = [ Message User [CbText "Fix the login bug"]
                   , Message Assistant [CbText "Sure"]
                   ]
        BC.writeFile (sdir </> "conversation.jsonl")
                     (BL.toStrict (mconcat (map convLine conv)))
        result <- firstUserMessageSnippetFast paths testSid
        result `shouldBe` Just "Fix the login bug"

    it "finds the first user message even when preceded by assistant messages" $
      withSystemTempDirectory "seal-transcript" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        let conv = [ Message Assistant [CbText "system prompt"]
                   , Message Assistant [CbText "preamble"]
                   , Message User [CbText "hello world"]
                   , Message Assistant [CbText "hi there"]
                   ]
        BC.writeFile (sdir </> "conversation.jsonl")
                     (BL.toStrict (mconcat (map convLine conv)))
        result <- firstUserMessageSnippetFast paths testSid
        result `shouldBe` Just "hello world"

    it "returns Nothing when no user message exists" $
      withSystemTempDirectory "seal-transcript" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        let conv = [ Message Assistant [CbText "just assistant"]
                   ]
        BC.writeFile (sdir </> "conversation.jsonl")
                     (BL.toStrict (mconcat (map convLine conv)))
        result <- firstUserMessageSnippetFast paths testSid
        result `shouldBe` Nothing

    it "returns Nothing when no transcript file exists" $ do
      let paths = fakePaths "/nonexistent-seal-test"
      result <- firstUserMessageSnippetFast paths testSid
      result `shouldBe` Nothing

    it "truncates long snippets to 80 chars + ellipsis" $
      withSystemTempDirectory "seal-transcript" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        let longMsg = T.replicate 120 "x"
            conv = [ Message User [CbText longMsg] ]
        BC.writeFile (sdir </> "conversation.jsonl")
                     (BL.toStrict (mconcat (map convLine conv)))
        result <- firstUserMessageSnippetFast paths testSid
        case result of
          Just snippet -> do
            T.length snippet `shouldBe` 81
            T.last snippet `shouldBe` '…'
          Nothing -> expectationFailure "expected Just snippet, got Nothing"

  describe "Seal.Gateway.Transcript.readTranscriptEntriesLimited" $ do
    let fakePaths stateDir =
          SealPaths { spHome = "", spState = stateDir, spConfig = ""
                    , spKeys = "", spCache = "" }
        testSid = case mkSessionId "20260701-120000-042" of
          Right s -> s
          Left e  -> error ("invalid sid: " ++ show e)
        convLineMsg :: Message -> BL.ByteString
        convLineMsg m = A.encode m <> "\n"
        entryLine :: EntryRecord -> BL.ByteString
        entryLine e = BL.fromStrict (encodeEntryRecordRaw e) <> "\n"
        mkEntry :: Text -> Int -> EntryKind -> EntryRecord
        mkEntry eid convLen kind = EntryRecord
          { erId = eid
          , erTimestamp = sampleTime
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
        getEntryId :: A.Value -> Maybe Text
        getEntryId (A.Object o) = case KeyMap.lookup (Key.fromString "id") o of
          Just (A.String t) -> Just t
          _ -> Nothing
        getEntryId _ = Nothing

    it "ReadAll returns all entries" $
      withSystemTempDirectory "seal-transcript" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        let conv = [ Message User [CbText "hi"]
                   , Message Assistant [CbText "hello"]
                   , Message User [CbText "how are you?"]
                   , Message Assistant [CbText "fine"]
                   ]
            evs = [ mkEntry "e0" 1 EKRequest
                  , mkEntry "e1" 2 EKResponse
                  , mkEntry "e2" 3 EKRequest
                  , mkEntry "e3" 4 EKResponse
                  ]
        BC.writeFile (sdir </> "conversation.jsonl")
                     (BL.toStrict (mconcat (map convLineMsg conv)))
        BC.writeFile (sdir </> "entries.jsonl")
                     (BL.toStrict (mconcat (map entryLine evs)))
        result <- readTranscriptEntriesLimited ReadAll paths "model-x" "2026-01-01T00:00:00.000Z" testSid
        length result `shouldBe` 4

    it "ReadLastN 2 returns only the last 2 entries with correct IDs" $
      withSystemTempDirectory "seal-transcript" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        let conv = [ Message User [CbText "hi"]
                   , Message Assistant [CbText "hello"]
                   , Message User [CbText "how are you?"]
                   , Message Assistant [CbText "fine"]
                   ]
            evs = [ mkEntry "e0" 1 EKRequest
                  , mkEntry "e1" 2 EKResponse
                  , mkEntry "e2" 3 EKRequest
                  , mkEntry "e3" 4 EKResponse
                  ]
        BC.writeFile (sdir </> "conversation.jsonl")
                     (BL.toStrict (mconcat (map convLineMsg conv)))
        BC.writeFile (sdir </> "entries.jsonl")
                     (BL.toStrict (mconcat (map entryLine evs)))
        result <- readTranscriptEntriesLimited (ReadLastN 2) paths "model-x" "2026-01-01T00:00:00.000Z" testSid
        length result `shouldBe` 2
        mapMaybe getEntryId result `shouldBe` ["e2", "e3"]

    it "ReadLastN larger than total returns all entries" $
      withSystemTempDirectory "seal-transcript" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        let conv = [ Message User [CbText "hi"]
                   , Message Assistant [CbText "hello"]
                   ]
            evs = [ mkEntry "e0" 1 EKRequest
                  , mkEntry "e1" 2 EKResponse
                  ]
        BC.writeFile (sdir </> "conversation.jsonl")
                     (BL.toStrict (mconcat (map convLineMsg conv)))
        BC.writeFile (sdir </> "entries.jsonl")
                     (BL.toStrict (mconcat (map entryLine evs)))
        result <- readTranscriptEntriesLimited (ReadLastN 100) paths "model-x" "2026-01-01T00:00:00.000Z" testSid
        length result `shouldBe` 2

    it "ReadLastN on conv-only (no entries.jsonl) returns last N conversation lines" $
      withSystemTempDirectory "seal-transcript" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        let conv = [ Message User [CbText "msg1"]
                   , Message Assistant [CbText "reply1"]
                   , Message User [CbText "msg2"]
                   , Message Assistant [CbText "reply2"]
                   , Message User [CbText "msg3"]
                   ]
        BC.writeFile (sdir </> "conversation.jsonl")
                     (BL.toStrict (mconcat (map convLineMsg conv)))
        result <- readTranscriptEntriesLimited (ReadLastN 2) paths "model-x" "2026-01-01T00:00:00.000Z" testSid
        length result `shouldBe` 2

  describe "Seal.Gateway.Transcript.sessionEntryFactsFast" $ do
    let fakePaths stateDir =
          SealPaths { spHome = "", spState = stateDir, spConfig = ""
                    , spKeys = "", spCache = "" }
        testSid = case mkSessionId "20260701-120000-042" of
          Right s -> s
          Left e  -> error ("invalid sid: " ++ show e)
        mkE :: EntryKind -> Int -> Maybe Usage -> EntryRecord
        mkE kind convLen mUsage = EntryRecord
          { erId = ""
          , erTimestamp = sampleTime
          , erKind = kind
          , erConvLen = convLen
          , erEnvelope = Nothing
          , erUsage = mUsage
          , erStop = Nothing
          , erDurationMs = Nothing
          , erHarness = Nothing
          , erCorrelation = Nothing
          , erMeta = Map.empty
          }
        writeEntries :: SealPaths -> SessionId -> [EntryRecord] -> IO ()
        writeEntries paths sid es = do
          let sdir = sessionDir paths sid
          createDirectoryIfMissing True sdir
          BC.writeFile (sdir </> "entries.jsonl")
            (BL.toStrict (mconcat (map (\e -> BL.fromStrict (encodeEntryRecordRaw e) <> "\n") es)))

    it "reports the LAST response's input+output, not a cumulative sum" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
        writeEntries paths testSid
          [ mkE EKRequest 1 Nothing
          , mkE EKResponse 2 (Just (Usage 100 20))
          , mkE EKRequest 3 Nothing
          , mkE EKResponse 4 (Just (Usage 150 30))
          , mkE EKRequest 5 Nothing
          , mkE EKResponse 6 (Just (Usage 400 50))
          ]
        f <- sessionEntryFactsFast paths testSid
        sefTokensUsed f `shouldBe` Just 450
        sefLastUserMessageAt f `shouldSatisfy` (/= Nothing)

    it "skips a zero-usage response and uses the previous non-zero one" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
        writeEntries paths testSid
          [ mkE EKRequest 1 Nothing
          , mkE EKResponse 2 (Just (Usage 120 40))
          , mkE EKRequest 3 Nothing
          , mkE EKResponse 4 (Just (Usage 0 0))
          ]
        f <- sessionEntryFactsFast paths testSid
        sefTokensUsed f `shouldBe` Just 160

    it "returns Nothing for both fields when there is no entries.jsonl" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        f <- sessionEntryFactsFast paths testSid
        sefTokensUsed f `shouldBe` Nothing
        sefLastUserMessageAt f `shouldBe` Nothing

    it "returns Nothing for tokens when every response reports zero usage" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
        writeEntries paths testSid
          [ mkE EKRequest 1 Nothing
          , mkE EKResponse 2 (Just (Usage 0 0))
          ]
        f <- sessionEntryFactsFast paths testSid
        sefTokensUsed f `shouldBe` Nothing
        sefLastUserMessageAt f `shouldSatisfy` (/= Nothing)

    it "names the newest message entry, skipping tool steps but not a turn failure" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
            named i k = (mkE k 1 Nothing) { erId = i }
            failure = (named "f1" EKHarness)
              { erHarness = Just "turn-failure", erMeta = Map.fromList [("failure", A.Null)] }
        writeEntries paths testSid
          [ named "r1" EKRequest, named "a1" EKResponse, named "h1" EKHarness ]
        f <- sessionEntryFactsFast paths testSid
        fmap fst (sefNewestEntry f) `shouldBe` Just "a1"
        writeEntries paths testSid
          [ named "r1" EKRequest, failure, named "h1" EKHarness ]
        g <- sessionEntryFactsFast paths testSid
        fmap fst (sefNewestEntry g) `shouldBe` Just "f1"

    it "names an entry without an id by its position, as the transcript does" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
        writeEntries paths testSid [ mkE EKRequest 1 Nothing, mkE EKResponse 2 Nothing ]
        f <- sessionEntryFactsFast paths testSid
        fmap fst (sefNewestEntry f) `shouldBe` Just "1"

    it "totals every response's input+output for the session" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
        writeEntries paths testSid
          [ mkE EKRequest 1 Nothing
          , mkE EKResponse 2 (Just (Usage 100 20))
          , mkE EKRequest 3 Nothing
          , mkE EKResponse 4 (Just (Usage 0 0))
          , mkE EKRequest 5 Nothing
          , mkE EKResponse 6 (Just (Usage 400 50))
          ]
        f <- sessionEntryFactsFast paths testSid
        sefTokensTotal f `shouldBe` Just 570

    it "has no token total when no response reported usage" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
        writeEntries paths testSid [ mkE EKRequest 1 Nothing, mkE EKResponse 2 (Just (Usage 0 0)) ]
        f <- sessionEntryFactsFast paths testSid
        sefTokensTotal f `shouldBe` Nothing

    it "is unchanged by a later in-progress request (no completed response yet)" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
        writeEntries paths testSid
          [ mkE EKRequest 1 Nothing
          , mkE EKResponse 2 (Just (Usage 200 50))
          , mkE EKRequest 3 Nothing
          ]
        f <- sessionEntryFactsFast paths testSid
        sefTokensUsed f `shouldBe` Just 250

    it "sums the tool-call tallies recorded across the session's entries" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
            withCounts ok failed e = e { erMeta = withTally (ToolTally ok failed) Map.empty }
        writeEntries paths testSid
          [ (mkE EKRequest 1 Nothing) { erMeta = Map.empty }
          , withCounts 2 1 (mkE EKRequest 2 Nothing)
          , withCounts 3 0 (mkE EKRequest 3 Nothing)
          ]
        f <- sessionEntryFactsFast paths testSid
        sefToolCalls f `shouldBe` Just (ToolTally 5 1)

    it "has no tool-call tally when no entry records one" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
        writeEntries paths testSid [ mkE EKRequest 1 Nothing, mkE EKResponse 2 (Just (Usage 1 1)) ]
        f <- sessionEntryFactsFast paths testSid
        sefToolCalls f `shouldBe` Nothing

    it "has no tool-call tally when there is no entries.jsonl" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
            sdir = sessionDir paths testSid
        createDirectoryIfMissing True sdir
        f <- sessionEntryFactsFast paths testSid
        sefToolCalls f `shouldBe` Nothing

    it "ignores a malformed toolCalls value in one entry, and still sums the rest" $
      withSystemTempDirectory "seal-facts" $ \stateDir -> do
        let paths = fakePaths stateDir
            withCounts ok failed e = e { erMeta = withTally (ToolTally ok failed) Map.empty }
        writeEntries paths testSid
          [ (mkE EKRequest 1 Nothing) { erMeta = Map.singleton "toolCalls" (String "nonsense") }
          , withCounts 4 2 (mkE EKRequest 2 Nothing)
          ]
        f <- sessionEntryFactsFast paths testSid
        sefToolCalls f `shouldBe` Just (ToolTally 4 2)

  describe "machines on the request entry (issue #477)" $ do

    it "attaches a ran machine to the request entry that follows it" $ do
      let teHarness = mkTe Request (shellExecMachinePayload "local" "c1")
          teRequest = mkTe Request (requestPayloadFor ["c1"])
          out = reconEntriesToFrontend 0 [teHarness, teRequest]
      length out `shouldBe` 1
      case out of
        [v] -> fateOf "c1" v `shouldBe` Just ("local", True)
        _   -> expectationFailure ("expected 1 entry, got " ++ show (length out))

    it "accumulates TWO harness entries into one map (c1 runs, c2 fails)" $ do
      let te1 = mkTe Request (shellExecMachinePayload "local" "c1")
          te2 = (mkTe Request $ object
                  [ "messages" .= ([] :: [Value])
                  , "harness"  .= Null
                  , "op"       .= object [ "name" .= String "BIN_EXEC" ]
                  , "machine"  .= String "alpha"
                  , "callId"   .= String "c2"
                  ])
                  { teMeta = Map.fromList [("error", String "machine")] }
          teRequest = mkTe Request (requestPayloadFor ["c1", "c2"])
          out = reconEntriesToFrontend 0 [te1, te2, teRequest]
      case out of
        [v] -> do
          fateOf "c1" v `shouldBe` Just ("local", True)
          fateOf "c2" v `shouldBe` Just ("alpha", False)
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

    it "records ran=False for a resolution failure (error: machine)" $ do
      let teHarness = (mkTe Request $ object
            [ "messages" .= ([] :: [Value])
            , "harness"  .= Null
            , "op"       .= object [ "name" .= String "SHELL_EXEC" ]
            , "machine"  .= String "forbidden"
            , "callId"   .= String "c2"
            ])
            { teMeta = Map.fromList [("error", String "machine")] }
          teRequest = mkTe Request (requestPayloadFor ["c2"])
          out = reconEntriesToFrontend 0 [teHarness, teRequest]
      case out of
        [v] -> fateOf "c2" v `shouldBe` Just ("forbidden", False)
        _   -> expectationFailure ("expected 1 entry, got " ++ show (length out))

    it "drops a harness entry that carries no callId (channel/CLI dispatch)" $ do
      let payload = object
            [ "messages" .= ([] :: [Value])
            , "harness"  .= Null
            , "op"       .= object [ "name" .= String "SHELL_EXEC" ]
            , "machine"  .= String "local"
            ]
          out = reconEntriesToFrontend 0
                  [ mkTe Request payload, mkTe Request (requestPayloadFor ["c9"]) ]
      case out of
        [v] -> machinesOf v `shouldBe` Nothing
        _   -> expectationFailure "expected 1 entry"

    it "CLEARS the map after attaching: a later request carries no machines" $ do
      let teHarness = mkTe Request (shellExecMachinePayload "local" "c1")
          teRequest = mkTe Request (requestPayloadFor ["c1"])
          out = reconEntriesToFrontend 0
                  [teHarness, teRequest, teRequest]
      length out `shouldBe` 2
      case out of
        [v1, v2] -> do
          fateOf "c1" v1 `shouldBe` Just ("local", True)
          -- a repeated call id in a later turn must not inherit this machine
          machinesOf v2 `shouldBe` Nothing
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

    it "does NOT ride onto a request that answers none of the pending calls" $ do
      -- A turn cut short after its response (Loop writes no following
      -- request) leaves a pending machine. The next request — an ordinary
      -- user message with no tool_results — must not carry it, even if it
      -- happens to reuse the same call id.
      let teHarness = mkTe Request (shellExecMachinePayload "local" "c1")
          nextRequest = mkTe Request (requestPayloadFor [])
          out = reconEntriesToFrontend 0 [teHarness, nextRequest]
      case out of
        [v] -> machinesOf v `shouldBe` Nothing
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

    it "attaches ONLY the ids this request answers (partial intersection)" $ do
      let teHarness = mkTe Request (shellExecMachinePayload "local" "c1")
          teHarness2 = mkTe Request (shellExecMachinePayload "alpha" "c2")
          teRequest = mkTe Request (requestPayloadFor ["c1"])
          out = reconEntriesToFrontend 0 [teHarness, teHarness2, teRequest]
      case out of
        [v] -> do
          fateOf "c1" v `shouldBe` Just ("local", True)
          fateOf "c2" v `shouldBe` Nothing
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

    it "clears on a request that answers none, so a LATER request reusing the id gets nothing" $ do
      let teHarness = mkTe Request (shellExecMachinePayload "local" "c1")
          bareRequest = mkTe Request (requestPayloadFor [])
          laterRequest = mkTe Request (requestPayloadFor ["c1"])
          out = reconEntriesToFrontend 0 [teHarness, bareRequest, laterRequest]
      case out of
        [v1, v2] -> do
          machinesOf v1 `shouldBe` Nothing
          machinesOf v2 `shouldBe` Nothing
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

    it "a user-surfacing harness entry with NO machine must not steal the map" $ do
      -- A SKILL_LOAD result entry (recordSkillLoadResult) carries neither
      -- machine nor callId, yet is direction Request and user-surfacing. It
      -- must not receive the pending map, nor clear it: the real request
      -- entry that follows is the carrier.
      let teHarness = mkTe Request (shellExecMachinePayload "local" "c4")
          teSkill = mkTe Request $ object
            [ "messages" .= ([] :: [Value])
            , "harness"  .= Null
            , "op"       .= object [ "name" .= String "SKILL_LOAD" ]
            ]
          teRequest = mkTe Request (requestPayloadFor ["c4"])
          out = reconEntriesToFrontend 0 [teHarness, teSkill, teRequest]
      length out `shouldBe` 2
      case out of
        [skillRow, req] -> do
          machinesOf skillRow `shouldBe` Nothing
          fateOf "c4" req `shouldBe` Just ("local", True)
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

    it "a harness entry with a machine never RECEIVES a map of its own" $ do
      let teSkill = mkTe Request $ object
            [ "messages" .= ([] :: [Value])
            , "harness"  .= Null
            , "op"       .= object [ "name" .= String "SKILL_LOAD" ]
            , "machine"  .= String "local"
            , "callId"   .= String "c5"
            ]
          teRequest = mkTe Request (requestPayloadFor ["c5"])
          out = reconEntriesToFrontend 0 [teSkill, teRequest]
      length out `shouldBe` 2
      case out of
        [skillRow, req] -> do
          machinesOf skillRow `shouldBe` Nothing
          fateOf "c5" req `shouldBe` Just ("local", True)
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

    it "a user-surfacing harness entry still surfaces AND contributes its machine" $ do
      let teHarness = mkTe Request $ object
            [ "messages" .= ([] :: [Value])
            , "harness"  .= Null
            , "op"       .= object [ "name" .= String "SETUP_REPO" ]
            , "machine"  .= String "local"
            , "callId"   .= String "c3"
            ]
          teRequest = mkTe Request (requestPayloadFor ["c3"])
          out = reconEntriesToFrontend 0 [teHarness, teRequest]
      length out `shouldBe` 2
      case out of
        [setupRow, req] -> do
          fateOf "c3" setupRow `shouldBe` Nothing
          fateOf "c3" req `shouldBe` Just ("local", True)
        other -> expectationFailure ("expected 2 entries, got " ++ show (length other))

  describe "end to end: dispatcher erMeta -> reconstruct -> machines on the request (issue #477)" $ do

    let ts = UTCTime (fromGregorian 2026 12 19) (secondsToDiffTime 0)
        harnessEntry' machine cid mErr = EntryRecord
          { erId = "h1", erTimestamp = ts, erKind = EKHarness, erConvLen = 0
          , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing
          , erDurationMs = Nothing, erHarness = Nothing, erCorrelation = Nothing
          , erMeta = Map.fromList
              ([ ("op", object ["name" .= String "SHELL_EXEC"])
               , ("machine", String machine)
               , ("callId", String cid)
               ] <> maybe [] (\e -> [("error", String e)]) mErr)
          }
        toolCall = ToolCallId "c1"
        requestEntry = EntryRecord
          { erId = "r1", erTimestamp = ts, erKind = EKRequest, erConvLen = 1
          , erEnvelope = Nothing, erUsage = Nothing, erStop = Nothing
          , erDurationMs = Nothing, erHarness = Nothing, erCorrelation = Nothing
          , erMeta = Map.empty
          }
        conv = [ Message User [CbToolResult toolCall [TrpText "ok"] False] ]

    it "carries a machine from an invocation entry to the request entry's map" $ do
      let out = reconEntriesToFrontend 0
                  (reconstruct conv [ harnessEntry' "local" "c1" Nothing, requestEntry ])
      case out of
        [v] -> fateOf "c1" v `shouldBe` Just ("local", True)
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))

    it "a resolution failure keeps ran=False across the same path" $ do
      let out = reconEntriesToFrontend 0
                  (reconstruct conv [ harnessEntry' "forbidden" "c1" (Just "machine"), requestEntry ])
      case out of
        [v] -> fateOf "c1" v `shouldBe` Just ("forbidden", False)
        other -> expectationFailure ("expected 1 entry, got " ++ show (length other))
