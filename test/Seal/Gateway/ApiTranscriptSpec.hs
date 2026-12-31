{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.Gateway.ApiTranscriptSpec (specWith) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromJust, isJust, listToMaybe)
import Data.Text qualified as T
import Data.Vector qualified as V
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Seal.Config.Paths (SealPaths (..), sessionDir)
import Seal.Core.Types (mkSessionId, ToolCallId (..), OpName (..))
import Seal.Gateway.API
import Seal.Providers.Class (ContentBlock (..), Message, pattern Message, Role (..), ToolResultPart (..))
import Seal.Gateway.ApiFixtures

-- | Takes the state dir the aggregate created, so the suite keeps
-- exactly one shared temp dir (see @Seal.Gateway.ApiSpec@).
specWith :: FilePath -> Spec
specWith sharedStateDir = do
  let mkPaths = fakePaths { spState = sharedStateDir }
      mkApp = apiApp <$> mkDepsFor mkPaths

  it "GET /api/sessions/<sid>/transcript returns 200 with [] (no file)" $ do
    app <- mkApp
    status <- runAppStatus app (testRequest methodGet ["api", "sessions", "sess1", "transcript"])
    status `shouldBe` 200

  it "GET /api/sessions/<sid>/transcript emits a Server-Timing header (missing source)" $ do
    app <- mkApp
    (status, _body, hdrs) <- runAppBodyHeaders app
      (testRequest methodGet ["api", "sessions", "sess1", "transcript"])
    status `shouldBe` 200
    -- The header must be present, name-cased correctly, and carry the
    -- `missing` source desc so the frontend can distinguish an empty
    -- response from a not-found session.
    let timing = lookup "Server-Timing" hdrs
    timing `shouldSatisfy` isJust
    BC.unpack (fromJust timing) `shouldContain` "src;desc=\"missing\""
    BC.unpack (fromJust timing) `shouldContain` "tt;dur=0;desc=\"total\""

  it "GET /api/sessions/<sid>/transcript emits a Server-Timing header naming the source and entry count" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      -- Indexed transcript format: write conversation.jsonl only (no entries.jsonl
      -- sidecar) so the source is TSConvOnly.
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hi there"]
                 , Message Assistant [CbText "hello back"]
                 ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      app <- apiApp <$> mkDepsFor paths
      (status, _body, hdrs) <- runAppBodyHeaders app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let timing = lookup "Server-Timing" hdrs
      timing `shouldSatisfy` isJust
      let t = BC.unpack (fromJust timing)
      t `shouldContain` "src;desc=\"conv-only\""
      t `shouldContain` "n;desc=\"2\""

  it "GET /api/sessions/<sid>/transcript rewrites conversation.jsonl blocks to Anthropic shape" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      -- Write a conversation.jsonl using the same on-disk shape the
      -- indexed transcript writer produces (GHC-Generics @tag@/@contents@).
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hi there"]
                 , Message Assistant [CbText "hello back"]
                 ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- No session.json -> smModel fallback is fine for this test; the
      -- active IORef holds fakeMeta so the model comes from there.
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 2
      -- Each conversation entry gets a distinct, stable id derived from its
      -- line index (conversation.jsonl carries no per-entry id). Without
      -- this, every entry would share id "" and the frontend's
      -- reconcileEntries dedup would collapse them onto the first entry,
      -- rendering the assistant message twice and dropping the user message.
      let ids = [ case e of { A.Object m -> lookupK "id" m; _ -> Nothing } | e <- arr ]
      ids `shouldBe` [ Just (A.String "0"), Just (A.String "1") ]
      -- The assistant (response) entry's payload must contain a text block
      -- in the Anthropic shape {type:"text", text:"..."}, NOT the
      -- generic-derived {tag:"CbText", contents:"..."} shape. Otherwise the
      -- frontend renders "(empty response)".
      let respEntry = arr !! 1
          o = case respEntry of { A.Object m -> m; _ -> error "not obj" }
          parsed = case lookupK "payload" o of
            Just v -> v
            Nothing -> error "no payload"
          contentBlocks = case parsed of
            A.Object m -> case lookupK "content" m of
              Just (A.Array a) -> a
              _ -> error "no content array"
            _ -> error "payload not object"
          firstBlock = case length contentBlocks of
            0 -> error "no blocks"
            _ -> contentBlocks V.! 0
          blockObj = case firstBlock of
            A.Object m -> m
            _ -> error "block not object"
      lookupK "type" blockObj `shouldBe` Just (A.String "text")
      lookupK "text" blockObj `shouldBe` Just (A.String "hello back")

  it "GET /api/sessions/<sid>/transcript rewrites CbToolUse and CbToolResult blocks to Anthropic shape" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      -- Write a conversation with tool_use (Assistant) + tool_result (User).
      -- The on-disk shape is aeson's default TaggedObject: CbToolUse fields
      -- are at the TOP LEVEL alongside "tag" (no "contents" wrapper). If
      -- cbToFrontend looks for them under "contents", it falls back to a
      -- text block with raw JSON — which is the bug this test guards against.
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "list files"]
                  , Message Assistant
                      [ CbToolUse (ToolCallId "call_0") (OpName "FILE_READ")
                          (A.object ["path" .= ("src/main.hs" :: T.Text)])
                      ]
                  , Message User
                      [ CbToolResult (ToolCallId "call_0")
                          [TrpText "module Main where"]
                          False
                      ]
                  , Message Assistant [CbText "done"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 4
      -- Entry 1 (Assistant tool_use) must produce a tool_use block, NOT a
      -- fallback text block with raw JSON.
      let respEntry = arr !! 1
          ro = case respEntry of { A.Object m -> m; _ -> error "resp not obj" }
          rparsed = case lookupK "payload" ro of
            Just v -> v
            Nothing -> error "no resp payload"
          rcontent = case rparsed of
            A.Object m -> case lookupK "content" m of
              Just (A.Array a) -> a
              _ -> error "no resp content array"
            _ -> error "resp payload not object"
          toolUseBlock = case rcontent V.! 0 of
            A.Object m -> m
            _ -> error "tool_use block not object"
      lookupK "type" toolUseBlock `shouldBe` Just (A.String "tool_use")
      lookupK "id"   toolUseBlock `shouldBe` Just (A.String "call_0")
      lookupK "name" toolUseBlock `shouldBe` Just (A.String "FILE_READ")
      -- Entry 2 (User tool_result) must produce a tool_result block, NOT a
      -- fallback text block. This is the entry that was rendering as a "You"
      -- message with raw JSON.
      let reqEntry = arr !! 2
          qo = case reqEntry of { A.Object m -> m; _ -> error "req not obj" }
          qparsed = case lookupK "payload" qo of
            Just v -> v
            Nothing -> error "no req payload"
          qmsgs = case qparsed of
            A.Object m -> case lookupK "messages" m of
              Just (A.Array a) -> a
              _ -> error "no messages array"
            _ -> error "req payload not object"
          qmsg = case qmsgs V.! 0 of
            A.Object m -> case lookupK "content" m of
              Just (A.Array a) -> a
              _ -> error "no msg content array"
            _ -> error "msg not object"
          toolResultBlock = case qmsg V.! 0 of
            A.Object m -> m
            _ -> error "tool_result block not object"
      lookupK "type"        toolResultBlock `shouldBe` Just (A.String "tool_result")
      lookupK "tool_use_id" toolResultBlock `shouldBe` Just (A.String "call_0")
      lookupK "is_error"    toolResultBlock `shouldBe` Just (A.Bool False)
      -- The content field must be rewritten from the on-disk ToolResultPart
      -- encoding (bare strings: ["module Main where"]) to the Anthropic
      -- shape: [{type:"text", text:"module Main where"}].
      case lookupK "content" toolResultBlock of
        Just (A.Array parts) -> do
          let p0 = case V.toList parts of (x : _) -> x; [] -> error "empty parts"
          case p0 of
            A.Object po -> do
              lookupK "type" po `shouldBe` Just (A.String "text")
              lookupK "text" po `shouldBe` Just (A.String "module Main where")
            _ -> error ("content part is not an object: " ++ show p0)
        other -> error ("content is not an array: " ++ show other)

  it "GET /api/sessions/<sid>/transcript?preview_bytes shortens a long tool result and says where it is" $
    withBigToolResult $ \app sidTxt big -> do
      let partOf body = case A.decode body :: Maybe [A.Value] of
            Just xs -> listToMaybe (drop 2 xs) >>= toolResultPart
            Nothing -> Nothing
      (_, full) <- runAppBody app (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      (partOf full >>= lookupK "text") `shouldBe` Just (A.String big)
      (status, body) <- runAppBody app
        (testRequestWithQuery ["api", "sessions", sidTxt, "transcript"] [("preview_bytes", Just "16")])
      status `shouldBe` 200
      let short = partOf body
      (short >>= lookupK "text") `shouldBe` Just (A.String (T.take 16 big))
      (short >>= lookupK "truncated") `shouldBe` Just (A.Bool True)
      (short >>= lookupK "totalBytes") `shouldBe` Just (A.toJSON (T.length big))
      (short >>= lookupK "ref") `shouldBe` Just (A.object ["entryId" .= ("2" :: T.Text), "block" .= (0 :: Int), "part" .= (0 :: Int)])

  it "GET /api/sessions/<sid>/transcript/tool-result gives slices that join to the whole result" $
    withBigToolResult $ \app sidTxt big -> do
      let ask offset = runAppBody app (testRequestWithQuery ["api", "sessions", sidTxt, "transcript", "tool-result"]
            [("entry", Just "2"), ("block", Just "0"), ("part", Just "0"), ("offset", Just (BC.pack (show offset))), ("limit", Just "300")])
          collect :: Int -> Int -> IO [T.Text]
          collect n offset
            | n > 10 = error "did not end"
            | otherwise = do
                (status, body) <- ask offset
                status `shouldBe` 200
                case A.decode body of
                  Just (A.Object o) -> do
                    lookupK "offset" o `shouldBe` Just (A.toJSON offset)
                    lookupK "totalBytes" o `shouldBe` Just (A.toJSON (T.length big))
                    let text = case lookupK "text" o of Just (A.String t) -> t; _ -> error "no text"
                    case lookupK "nextOffset" o of
                      Just (A.Number next) -> (text :) <$> collect (n + 1) (round next)
                      _ -> pure [text]
                  _ -> error ("not an object: " <> show body)
      slices <- collect 0 16
      map T.length slices `shouldBe` [300, 300, 300, 84]
      T.concat (T.take 16 big : slices) `shouldBe` big
      (past, _) <- ask (1001 :: Int)
      past `shouldBe` 400
      (other, _) <- runAppBody app (testRequestWithQuery ["api", "sessions", sidTxt, "transcript", "tool-result"]
        [("entry", Just "1"), ("block", Just "0"), ("part", Just "0"), ("offset", Just "0")])
      other `shouldBe` 404

  it "GET /api/sessions/<sid>/transcript pulls per-entry timestamps from entries.jsonl" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hi there"]
                  , Message Assistant [CbText "hello back"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- entries.jsonl with two request/response entries carrying distinct
      -- timestamps, plus an interspersed harness entry (opcode invocation)
      -- that must be filtered out — it has no corresponding conv line.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.100Z\",\"kind\":\"request\",\"convLen\":1}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:00.500Z\",\"kind\":\"harness\",\"convLen\":0,\"meta\":{\"op\":{\"name\":\"MEMORY_READ\"}}}"
        , "{\"id\":\"\",\"ts\":\"2026-07-01T12:00:01.234Z\",\"kind\":\"response\",\"convLen\":2}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 2
      -- Each conv line gets its timestamp from the matching request/response
      -- entry (NOT the harness entry, NOT the session's smCreatedAt fallback).
      -- Without this fix, both entries shared smCreatedAt and rendered
      -- identical timestamps.
      let tsOf e = case e of
            A.Object m -> lookupK "timestamp" m
            _          -> Nothing
          firstEntry = case arr of
            (x:_) -> x
            []    -> error "expected at least one entry"
      tsOf firstEntry `shouldBe` Just (A.String "2026-07-01T12:00:00.100Z")
      tsOf (arr !! 1) `shouldBe` Just (A.String "2026-07-01T12:00:01.234Z")

  it "GET /api/sessions/<sid>/transcript includes the system prompt in request payloads (indexed transcript format)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hello"] ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- entries.jsonl: one request entry carrying an envelope delta with
      -- system = "You are a helpful assistant." The reconstruct path folds
      -- this delta and the frontend's transcriptToMessages extracts the
      -- `system` field into a collapsed "System" row at the top of the
      -- session. Without the system field in the payload, the row is absent.
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"e1\",\"ts\":\"2026-07-01T12:00:00.000Z\",\"kind\":\"request\",\"convLen\":1,\"envelope\":{\"model\":\"claude-sonnet-4-20250514\",\"system\":\"You are a helpful assistant.\",\"tools\":[],\"toolChoice\":\"ToolAuto\",\"maxTokens\":65536}}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 1
      -- The request entry's payload must carry a `system` field with the
      -- system prompt text. The frontend reads `parsed.system` to synthesize
      -- the collapsed "System" row.
      let reqEntry = case arr of
            (x:_) -> x
            []    -> error "expected at least one entry"
          ro = case reqEntry of { A.Object m -> m; _ -> error "req not obj" }
          rparsed = case lookupK "payload" ro of
            Just v -> v
            Nothing -> error "no req payload"
          systemField = case rparsed of
            A.Object m -> lookupK "system" m
            _          -> Nothing
      systemField `shouldBe` Just (A.String "You are a helpful assistant.")

  it "GET /api/sessions/<sid>/transcript lowercases message roles for the frontend (indexed transcript format)" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hello world"] ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      BC.writeFile (sdir </> "entries.jsonl") $ BC.pack $ unlines
        [ "{\"id\":\"e1\",\"ts\":\"2026-07-01T12:00:00.000Z\",\"kind\":\"request\",\"convLen\":1,\"envelope\":{\"model\":\"claude-sonnet-4-20250514\",\"system\":\"You are helpful.\",\"tools\":[],\"toolChoice\":\"ToolAuto\",\"maxTokens\":65536}}"
        ]
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 1
      let reqEntry = case arr of
            (x:_) -> x
            []    -> error "expected at least one entry"
          ro = case reqEntry of { A.Object m -> m; _ -> error "req not obj" }
          rparsed = case lookupK "payload" ro of
            Just v -> v
            Nothing -> error "no req payload"
          msgs = case rparsed of
            A.Object m -> case lookupK "messages" m of
              Just (A.Array a) -> a
              _                -> error "no messages array"
            _ -> error "payload not object"
          firstMsg = case msgs V.! 0 of
            A.Object m -> m
            _          -> error "msg not object"
      -- GHC-Generics encodes Role as "User"/"Assistant" (capitalized); the
      -- frontend checks `msg.role === "user"` (lowercase). The rewrite must
      -- lowercase the role or the user's first message won't render.
      lookupK "role" firstMsg `shouldBe` Just (A.String "user")
      lookupK "content" firstMsg `shouldSatisfy` isJustArray

  it "GET /api/sessions/<sid>/transcript falls back to smCreatedAt when entries.jsonl is absent" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120000-042"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
      createDirectoryIfMissing True sdir
      let convLine :: Message -> BL.ByteString
          convLine m = A.encode m <> "\n"
          conv = [ Message User [CbText "hi"]
                  , Message Assistant [CbText "hey"]
                  ]
      BC.writeFile (sdir </> "conversation.jsonl") (BL.toStrict (mconcat (map convLine conv)))
      -- No entries.jsonl → both entries fall back to smCreatedAt (the
      -- fakeMeta's createdAt is 2026-01-01T00:00:00Z). They'll share the
      -- fallback timestamp, matching the pre-fix behavior for sessions
      -- without entries.jsonl.
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 2
      let tsOf e = case e of
            A.Object m -> lookupK "timestamp" m
            _          -> Nothing
          firstEntry = case arr of
            (x:_) -> x
            []    -> error "expected at least one entry"
      -- showIso (UTCTime (fromGregorian 2026 1 1) 0) = "2026-01-01T00:00:00.000Z"
      tsOf firstEntry `shouldBe` Just (A.String "2026-01-01T00:00:00.000Z")
      tsOf (arr !! 1) `shouldBe` Just (A.String "2026-01-01T00:00:00.000Z")

  -- ------------------------------------------------------------------
  -- GET /api/sessions/<sid>/transcript?limit=N — query-param limit tests
  -- ------------------------------------------------------------------

  it "GET /api/sessions/<sid>/transcript?limit=2 returns only the 2 most recent entries" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120001-100"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
          convPath = sdir </> "conversation.jsonl"
      createDirectoryIfMissing True sdir
      let mkEntry n = A.object
            [ "kind" A..= ("user" :: T.Text)
            , "text" A..= T.pack ("msg-" <> show (n :: Int))
            ]
          bs = mconcat [A.encode (mkEntry n) <> "\n" | n <- [1..5]]
      BL.writeFile convPath bs
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequestWithQuery ["api", "sessions", sidTxt, "transcript"]
          [("limit", Just "2")])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 2

  it "GET /api/sessions/<sid>/transcript?limit=0 returns empty array" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120002-200"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
          convPath = sdir </> "conversation.jsonl"
      createDirectoryIfMissing True sdir
      let mkEntry = A.object
            [ "kind" A..= ("user" :: T.Text)
            , "text" A..= ("only" :: T.Text)
            ]
      BL.writeFile convPath (A.encode mkEntry <> "\n")
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequestWithQuery ["api", "sessions", sidTxt, "transcript"]
          [("limit", Just "0")])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      arr `shouldBe` []

  it "GET /api/sessions/<sid>/transcript?limit=999 returns all entries when limit > count" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120003-300"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
          convPath = sdir </> "conversation.jsonl"
      createDirectoryIfMissing True sdir
      let mkEntry n = A.object
            [ "kind" A..= ("user" :: T.Text)
            , "text" A..= T.pack ("msg-" <> show (n :: Int))
            ]
          bs = mconcat [A.encode (mkEntry n) <> "\n" | n <- [1..3]]
      BL.writeFile convPath bs
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequestWithQuery ["api", "sessions", sidTxt, "transcript"]
          [("limit", Just "999")])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 3

  it "GET /api/sessions/<sid>/transcript without limit returns all entries" $
    withSystemTempDirectory "seal-api" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260701-120004-400"
          sid = case mkSessionId sidTxt of Right s -> s; Left _ -> error "sid"
          sdir = sessionDir paths sid
          convPath = sdir </> "conversation.jsonl"
      createDirectoryIfMissing True sdir
      let mkEntry n = A.object
            [ "kind" A..= ("user" :: T.Text)
            , "text" A..= T.pack ("msg-" <> show (n :: Int))
            ]
          bs = mconcat [A.encode (mkEntry n) <> "\n" | n <- [1..4]]
      BL.writeFile convPath bs
      deps <- mkDepsFor paths
      let app = apiApp deps
      (status, body) <- runAppBody app
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      let arr = case A.decode body :: Maybe [A.Value] of
            Just xs -> xs
            Nothing -> error ("could not decode transcript body: " ++ show body)
      length arr `shouldBe` 4
