module Seal.Config.PathsReadDirSpec (spec) where

import Data.Either (fromRight)
import Data.Text (pack)
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Config.Paths
  ( SealPaths (..)
  , sessionReadDir
  , sessionTranscriptDir, SessionTranscriptFiles (..)
  , sessionDir
  , agentSessionDir
  )
import Seal.Core.Types (mkSessionId)

spec :: Spec
spec = describe "sessionReadDir" $ do

  it "reads a top-level session that has a conversation file, without scanning" $
    withSystemTempDirectory "seal-readdir" $ \tmp -> do
      let paths = mkPaths tmp
          sid   = sidOf "20260701-120000-001"
      createDirectoryIfMissing True (sessionDir paths sid)
      writeFile (sessionDir paths sid </> "conversation.jsonl") ""
      sessionReadDir paths sid `shouldReturn` sessionDir paths sid

      -- A session with only the LEGACY transcript file is still its own
      -- directory: without this, every legacy session would cost a scan of
      -- every parent's agents/ subtree.
      let legacy = sidOf "20260701-120000-002"
      createDirectoryIfMissing True (sessionDir paths legacy)
      writeFile (sessionDir paths legacy </> "transcript.jsonl") ""
      sessionReadDir paths legacy `shouldReturn` sessionDir paths legacy

  it "reads a nested child from its parent's agents directory" $
    withSystemTempDirectory "seal-readdir" $ \tmp -> do
      let paths    = mkPaths tmp
          parent   = sidOf "20260701-120000-003"
          child    = sidOf "20260701-120000-004"
          childDir = agentSessionDir paths parent child
      createDirectoryIfMissing True childDir
      writeFile (childDir </> "conversation.jsonl") ""
      sessionReadDir paths child `shouldReturn` childDir

  it "finds a grandchild, whose own parent is itself a top-level session" $
    withSystemTempDirectory "seal-readdir" $ \tmp -> do
      let paths       = mkPaths tmp
          child       = sidOf "20260701-120000-006"
          grandchild  = sidOf "20260701-120000-007"
          gcDir       = agentSessionDir paths child grandchild
      createDirectoryIfMissing True gcDir
      writeFile (gcDir </> "conversation.jsonl") ""
      -- A delegated child of a delegated child still hangs off a session that
      -- is itself top-level: a nested child's parent directory is the child's
      -- dir, which sits directly under sessions/. So the one-level scan in
      -- resolveChildSessionPath does find it. Deepening the scan is therefore
      -- NOT needed for resolution; it will be needed for the panel's list,
      -- which walks a tree rather than resolving one id.
      sessionReadDir paths grandchild `shouldReturn` gcDir

  it "falls back to the session's own directory when nothing is found" $
    withSystemTempDirectory "seal-readdir" $ \tmp -> do
      let paths = mkPaths tmp
          sid   = sidOf "20260701-120000-008"
      sessionReadDir paths sid `shouldReturn` sessionDir paths sid

  describe "sessionTranscriptDir" $ do
    it "derives all four transcript files from one resolved directory" $
      withSystemTempDirectory "seal-readdir" $ \tmp -> do
        let paths    = mkPaths tmp
            parent   = sidOf "20260701-120000-009"
            child    = sidOf "20260701-120000-010"
            childDir = agentSessionDir paths parent child
        createDirectoryIfMissing True childDir
        writeFile (childDir </> "conversation.jsonl") ""
        files <- sessionTranscriptDir paths child
        -- The point: a child's four paths must not disagree about which
        -- directory they live in. Before this change the gateway derived
        -- every one of them from the session id, so a child's read looked in
        -- sessions/<child>/ and found nothing.
        stfConversation files `shouldBe` childDir </> "conversation.jsonl"
        stfEntries files      `shouldBe` childDir </> "entries.jsonl"
        stfIndex files        `shouldBe` childDir </> "conversation.idx"
        stfLegacy files       `shouldBe` childDir </> "transcript.jsonl"

  where
    mkPaths root =
      SealPaths root (root </> "config") (root </> "state") (root </> "keys") (root </> "cache")

    sidOf t = fromRight (error ("bad session id: " <> t)) (mkSessionId (pack t))
