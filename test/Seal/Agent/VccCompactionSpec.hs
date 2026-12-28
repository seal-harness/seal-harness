{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.VccCompactionSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec

import Seal.Agent.VccCompaction
import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class

userMsg :: Text -> Message
userMsg t = Message User [CbText t]

assistantMsg :: Text -> Message
assistantMsg t = Message Assistant [CbText t]

assistantTool :: Text -> Text -> Value -> Message
assistantTool cid name input =
  Message Assistant [CbToolUse (ToolCallId cid) (OpName name) input]

toolResult :: Text -> Text -> Bool -> Message
toolResult cid name isError =
  Message User [CbToolResult (ToolCallId cid) [TrpText name] isError]

cfg :: VccConfig
cfg = defaultVccConfig { _vccConfig_trackCommands = ["gh"] }

spec :: Spec
spec = describe "Seal.Agent.VccCompaction" $ do

  describe "vccCompile" $ do
    it "extracts sections and a brief transcript with #N refs" $ do
      let msgs =
            [ userMsg "Fix the auth bug"
            , assistantTool "tc1" "FILE_READ" (object ["path" .= ("src/a.hs" :: Text)])
            , toolResult "tc1" "contents of a" False
            , assistantTool "tc2" "FILE_WRITE" (object ["path" .= ("src/b.hs" :: Text), "content" .= ("x" :: Text)])
            , toolResult "tc2" "wrote b" False
            , assistantTool "tc3" "SHELL_EXEC" (object ["command" .= ("git commit -m \"fix: auth\"" :: Text)])
            , toolResult "tc3" "[main abc1234] fix: auth" False
            , assistantTool "tc4" "SHELL_EXEC" (object ["command" .= ("gh pr list && echo done" :: Text)])
            , toolResult "tc4" "PR list" False
            , assistantMsg "Done."
            ]
          s = vccCompile cfg 0 Nothing msgs
      s `shouldSatisfy` T.isInfixOf "[Files And Changes]"
      s `shouldSatisfy` T.isInfixOf "Read: src/a.hs"
      s `shouldSatisfy` T.isInfixOf "Modified: src/b.hs"
      s `shouldSatisfy` T.isInfixOf "[Commits]"
      s `shouldSatisfy` T.isInfixOf "abc1234: fix: auth"
      s `shouldSatisfy` T.isInfixOf "[Tracked Commands]"
      s `shouldSatisfy` T.isInfixOf "gh: gh pr list"
      s `shouldSatisfy` T.isInfixOf "[User Messages]"
      s `shouldSatisfy` T.isInfixOf "- Fix the auth bug"
      s `shouldSatisfy` T.isInfixOf "[user]"
      s `shouldSatisfy` T.isInfixOf "(#0)"
      s `shouldSatisfy` T.isInfixOf "(#1)"
      s `shouldSatisfy` T.isInfixOf "---"
      s `shouldSatisfy` T.isInfixOf "VCC_RECALL"

    it "keeps the previous summary's sections when merging" $ do
      let previous = T.unlines
            [ "[Files And Changes]"
            , "- Modified: old.hs"
            , ""
            , "[User Messages]"
            , "- old request"
            , ""
            , "---"
            , ""
            , "[user]"
            , "old line"
            ]
          msgs = [userMsg "new request", assistantMsg "ok"]
          s = vccCompile cfg 5 (Just previous) msgs
      s `shouldSatisfy` T.isInfixOf "Modified: old.hs"
      s `shouldSatisfy` T.isInfixOf "- old request"
      s `shouldSatisfy` T.isInfixOf "- new request"
      s `shouldSatisfy` T.isInfixOf "old line"
      s `shouldSatisfy` T.isInfixOf "[assistant]"

    it "returns empty text when there is nothing to summarize" $
      vccCompile cfg 0 Nothing [] `shouldBe` ""

  describe "vccCompaction" $ do
    it "folds everything before the last user turn and keeps that tail verbatim" $ do
      let msgs =
            [ userMsg "first request"
            , assistantMsg "first reply"
            , userMsg "second request"
            , assistantMsg "second reply"
            ]
      let c = cfg { _vccConfig_smartKeepTail = False }
      fmap snd (vccCompaction c 10 Nothing msgs) `shouldBe` Just 12
      fmap fst (vccCompaction c 10 Nothing msgs) `shouldSatisfy`
        maybe False (T.isInfixOf "- first request")

    it "respects keep_user_turns" $ do
      let msgs =
            [ userMsg "one", assistantMsg "a1"
            , userMsg "two", assistantMsg "a2"
            , userMsg "three", assistantMsg "a3"
            ]
          c = cfg { _vccConfig_keepUserTurns = 2, _vccConfig_smartKeepTail = False }
      fmap snd (vccCompaction c 0 Nothing msgs) `shouldBe` Just 2

    it "returns Nothing when there is nothing renderable" $ do
      vccCompaction cfg 0 Nothing [Message Assistant []] `shouldBe` Nothing
