{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.VccRecallSpec (spec) where

import Data.Aeson (object, (.=))
import Data.Aeson qualified as A
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Agent.VccRecall
import Seal.Core.Types (OpName (..), ToolCallId (..), mkSessionId)
import Seal.ISA.Opcode (OpResult (..), localBackend, opRun)
import Seal.ISA.Ops.SessionSpec (mkPaths, runTestApp, seedConversation)
import Seal.ISA.Ops.Vcc (vccRecallOp)
import Seal.Providers.Class

userMsg :: Text -> Message
userMsg t = Message User [CbText t]

assistantTool :: Text -> Text -> Message
assistantTool cid path =
  Message Assistant [CbToolUse (ToolCallId cid) (OpName "FILE_WRITE")
    (object ["path" .= path, "content" .= ("line1\nline2\nline3" :: Text)])]

toolResult :: Text -> Text -> Message
toolResult cid text =
  Message User [CbToolResult (ToolCallId cid) [TrpText text] False]

msgs :: [Message]
msgs =
  [ userMsg "fix the auth token bug"
  , assistantTool "tc1" "src/auth/session.ts"
  , toolResult "tc1" "wrote src/auth/session.ts"
  , userMsg "now update the redis cache"
  , Message Assistant [CbText "updated redis cache"]
  ]

spec :: Spec
spec = describe "Seal.Agent.VccRecall" $ do

  it "searches terms and ranks the best match first" $ do
    let out = runRecall msgs (defaultRequest { _recallRequest_query = Just "redis cache" })
        at needle = T.length (fst (T.breakOn needle out))
    out `shouldSatisfy` T.isInfixOf "redis"
    out `shouldSatisfy` T.isInfixOf "#4"
    out `shouldSatisfy` T.isInfixOf "#3"
    at "#4" `shouldSatisfy` (< at "#3")

  it "expands one entry in full" $ do
    let out = runRecall msgs (defaultRequest { _recallRequest_expand = [0] })
    out `shouldSatisfy` ("fix the auth token bug" `T.isInfixOf`)

  it "reads a range in order and pages it" $ do
    let out = runRecall msgs (defaultRequest { _recallRequest_range = Just (0, 2) })
        pages = replicate 25 (userMsg "x")
        page1 = runRecall pages (defaultRequest { _recallRequest_range = Just (0, 24) })
        page2 = runRecall pages (defaultRequest { _recallRequest_range = Just (0, 24), _recallRequest_page = 2 })
    out `shouldSatisfy` ("#0" `T.isInfixOf`)
    out `shouldSatisfy` ("#1" `T.isInfixOf`)
    out `shouldSatisfy` ("#2" `T.isInfixOf`)
    page1 `shouldSatisfy` T.isInfixOf "#19"
    page1 `shouldNotSatisfy` T.isInfixOf "#20"
    page2 `shouldSatisfy` T.isInfixOf "#20"
    page2 `shouldSatisfy` T.isInfixOf "#24"
    page2 `shouldNotSatisfy` T.isInfixOf "#0 ["

  it "lists touched files in mode=touched" $ do
    let out = runRecall msgs (defaultRequest { _recallRequest_mode = Just "touched" })
    out `shouldSatisfy` ("src/auth/session.ts" `T.isInfixOf`)
    out `shouldSatisfy` ("#1" `T.isInfixOf`)

  it "drills into #N:path content" $ do
    let out = runRecall msgs (defaultRequest { _recallRequest_query = Just "#1:session.ts" })
    out `shouldSatisfy` ("line1" `T.isInfixOf`)
    out `shouldSatisfy` ("line2" `T.isInfixOf`)

  it "caps a large result at 50 KB" $ do
    let big = T.replicate 60000 "a"
        bigMsgs = [userMsg big, Message Assistant [CbText big]]
        out = runRecall bigMsgs (defaultRequest { _recallRequest_expand = [0] })
    T.length out `shouldSatisfy` (< 52000)
    out `shouldSatisfy` ("clipped at 50 KB" `T.isInfixOf`)

  it "VCC_RECALL reads conversation.jsonl and answers a query" $
    withSystemTempDirectory "seal-vcc-op" $ \root -> do
      case mkSessionId "20260101-000000-001" of
        Left err -> expectationFailure ("bad session id: " <> T.unpack err)
        Right sid -> do
          let line m = TE.decodeUtf8 (BL.toStrict (A.encode m))
          seedConversation (mkPaths root) sid (map line msgs)
          r <- runTestApp (opRun (vccRecallOp (mkPaths root) sid) localBackend
                            (object ["query" .= ("redis" :: Text)]))
          orIsError r `shouldBe` False
          case orParts r of
            [TrpText t] -> do
              t `shouldSatisfy` T.isInfixOf "#4"
              t `shouldSatisfy` T.isInfixOf "redis"
            _ -> expectationFailure "expected one text part"
