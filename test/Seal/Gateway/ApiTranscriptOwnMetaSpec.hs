{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE OverloadedStrings #-}
-- The regression tests for reading a session's OWN metadata when reconstructing
-- its transcript, and for reading a sub-agent's transcript where it actually
-- lives. Each case gives the requested session a model distinct from the
-- focused session's, which is what the bug confused.
module Seal.Gateway.ApiTranscriptOwnMetaSpec (spec) where

import Data.Aeson ((.=))
import Data.Aeson qualified as A
import Data.Aeson.Key (fromText)
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Types (methodGet)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths (SealPaths (..), sessionDir, agentSessionDir)
import Seal.Gateway.API (apiApp)
import Seal.Gateway.ApiFixtures (fakePaths, mkDepsFor, runAppBody, testRequest)
import Seal.Core.Types (SessionId, mkSessionId, sessionIdText)
import Seal.Providers.Class (ContentBlock (..), pattern Message, Role (..))
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine)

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

  where
    sidOf t = either (error . T.unpack) id (mkSessionId t)

    msg r t = Message r [CbText t]

    seedSession dir sid model conv = do
      createDirectoryIfMissing True dir
      BL.writeFile (dir </> "session.json") (A.encode (metaJson sid model))
      writeConversation dir conv

    writeConversation dir conv = do
      createDirectoryIfMissing True dir
      BL.writeFile (dir </> "conversation.jsonl")
        (BL.concat [ encode' m | m <- conv ])
      where encode' m = BL.fromStrict (encodeConvLine (ConvLine m)) <> "\n"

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
