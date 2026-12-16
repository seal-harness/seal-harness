{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE OverloadedStrings #-}
-- The regression tests for reading a session's OWN metadata when reconstructing
-- its transcript, and for reading a sub-agent's transcript where it actually
-- lives. Each case gives the requested session a model distinct from the
-- focused session's, which is what the bug confused.
module Seal.Gateway.ApiTranscriptOwnMetaSpec (spec) where

import Control.Exception (IOException, catch)
import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key (fromText)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing, removeFile)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths (SealPaths (..), sessionDir, agentSessionDir)
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.Gateway.ApiFixtures
  (fakePaths, mkDepsFor, runAppBody, testRequest, testRequestWithQuery)
import Seal.Core.Types (OpName (..), SessionId, ToolCallId (..), mkSessionId, sessionIdText)
import Seal.Gateway.ToolResultPreview (newPartCache)
import Seal.Providers.Class
  (ContentBlock (..), ToolResultPart (..), pattern Message, Role (..))
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine)
import Seal.Transcript.ConvIndex (buildIndex)

spec :: Spec
spec = describe "the transcript reader resolves the session it was asked for" $ do

  it "names the requested session's own model, not the focused session's" $
    withSystemTempDirectory "seal-ownmeta" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260702-090000-001"
          sid = sidOf sidTxt
      seedSession (sessionDir paths sid) sid "session-model"
        [ msg User "hi there", msg Assistant "hello back" ]
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      -- The focused session (fakeMeta) is "llama3". Before the fix this read
      -- reported "llama3" for every session, whatever the session said.
      responseModels body `shouldBe` ["session-model"]

  it "falls back to the focused session's model when the session has none of its own" $
    withSystemTempDirectory "seal-ownmeta" $ \stateDir -> do
      let paths = fakePaths { spState = stateDir }
          sidTxt = "20260702-090000-002"
          sid = sidOf sidTxt
      -- No session.json: there is nothing else to go on, so the previous
      -- fallback is kept. Only a session that records its own model changes.
      writeConversation (sessionDir paths sid)
        [ msg User "hi there", msg Assistant "hello back" ]
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", sidTxt, "transcript"])
      status `shouldBe` 200
      responseModels body `shouldBe` ["llama3"]

  it "reads a sub-agent's transcript from under the parent that started it" $
    withSystemTempDirectory "seal-ownmeta" $ \stateDir -> do
      let paths    = fakePaths { spState = stateDir }
          parent   = sidOf "20260702-090000-003"
          child    = sidOf "20260702-090000-004"
          childDir = agentSessionDir paths parent child
      -- A child lives under its parent, never at sessions/<child>. Before this
      -- change every path was derived from the session id, so a child's read
      -- looked in a directory that does not exist and returned [].
      seedSession childDir child "child-model"
        [ msg User "child task", msg Assistant "child result" ]
      deps <- mkDepsFor paths
      (status, body) <- runAppBody (apiApp deps)
        (testRequest methodGet ["api", "sessions", sessionIdText child, "transcript"])
      status `shouldBe` 200
      length (entries body) `shouldBe` 2
      responseModels body `shouldBe` ["child-model"]

  -- The part cache keys a slice on the transcript's size, so a transcript that
  -- grew re-reads. For a CHILD the size used to be summed from sessions/<sid>,
  -- where none of its files are, so every size read 0: the key never changed
  -- and a grown child transcript kept serving the slice it had already read.
  -- The unit test for 'cachedPart' cannot see this — it passes whatever sizes
  -- the caller computes — so the check has to be at the route.
  it "re-reads a child's tool-result slice after its transcript grows" $
    withSystemTempDirectory "seal-ownmeta-cache" $ \stateDir -> do
      let paths    = fakePaths { spState = stateDir }
          parent   = sidOf "20260702-090000-005"
          child    = sidOf "20260702-090000-006"
          childDir = agentSessionDir paths parent child
          convPath = childDir </> "conversation.jsonl"
          idxPath  = childDir </> "conversation.idx"
          writeChild toolText = do
            createDirectoryIfMissing True childDir
            BL.writeFile convPath $ BL.concat
              [ encode' (msg User "go") <> "\n"
              , encode' (Message Assistant
                  [CbToolUse (ToolCallId "call_0") (OpName "SHELL_EXEC") (A.object [])]) <> "\n"
              , encode' (Message User
                  [CbToolResult (ToolCallId "call_0") [TrpText toolText] False]) <> "\n"
              ]
            -- Rebuild the index for each write, or the reader keeps the old
            -- line count and the fixture fails for the wrong reason.
            ignoreMissing (removeFile idxPath)
            _ <- buildIndex convPath idxPath
            pure ()
      cache <- newPartCache
      writeChild "FIRST"
      base <- mkDepsFor paths
      let deps = base { adPartCache = Just cache }
          slice = runAppBody (apiApp deps)
            (testRequestWithQuery
              ["api", "sessions", sessionIdText child, "transcript", "tool-result"]
              [ ("entry", Just "2"), ("block", Just "0"), ("part", Just "0")
              , ("offset", Just "0"), ("limit", Just "64") ])
      (firstStatus, firstBody) <- slice
      firstStatus `shouldBe` 200
      sliceTextOf firstBody `shouldBe` "FIRST"
      -- Grow it. Same (session, entry, block, part); different text.
      writeChild "SECOND-AND-LONGER"
      (secondStatus, secondBody) <- slice
      secondStatus `shouldBe` 200
      sliceTextOf secondBody `shouldBe` "SECOND-AND-LONGER"

  where
    sidOf t = either (error . T.unpack) id (mkSessionId t)

    msg r t = Message r [CbText t]

    -- One conversation line, newline-terminated. Hoisted out of
    -- 'writeConversation' so the part-cache test below writes the same shape.
    encode' m = BL.fromStrict (encodeConvLine (ConvLine m)) <> "\n"

    ignoreMissing act = act `catch` \(_ :: IOException) -> pure ()

    sliceTextOf body = case A.decode body :: Maybe A.Value of
      Just (A.Object o) -> case lookupText "text" o of
        Just t -> t
        Nothing -> error ("no text field in " <> show body)
      _ -> error ("not a JSON object: " <> show body)

    seedSession dir sid model conv = do
      createDirectoryIfMissing True dir
      BL.writeFile (dir </> "session.json") (A.encode (metaJson sid model))
      writeConversation dir conv

    writeConversation dir conv = do
      createDirectoryIfMissing True dir
      BL.writeFile (dir </> "conversation.jsonl")
        (BL.concat [ encode' m | m <- conv ])

    metaJson :: SessionId -> Text -> A.Value
    metaJson sid model = A.object
      [ "id" .= sessionIdText sid
      , "provider" .= ("ollama" :: Text)
      , "model" .= model
      , "channel" .= ("cli" :: Text)
      , "seal_front_matter" .= True
      , "created_at" .= ("2026-07-02T09:00:00Z" :: Text)
      , "last_active" .= ("2026-07-02T09:00:00Z" :: Text)
      , "agent_chosen" .= False
      , "model_chosen" .= False
      ]

    entries body = fromMaybe [] (A.decode body :: Maybe [A.Value])

    -- The model named by each response-direction entry.
    responseModels body =
      [ m
      | A.Object o <- entries body
      , lookupText "direction" o == Just "response"
      , Just m <- [lookupText "model" o]
      ] :: [Text]

    lookupText k o = case KeyMap.lookup (fromText k) o of
      Just (A.String s) -> Just s
      _ -> Nothing
