{-# LANGUAGE OverloadedStrings #-}
-- | The tally of tool calls in one batch: how many came back fine and how
-- many failed, from the blocks the loop pairs up.
module Seal.Transcript.ToolTallySpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Test.Hspec
import Test.QuickCheck

import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class (ContentBlock (..), ToolResultPart (..))
import Seal.Transcript.ToolTally

use :: Text -> Text -> ContentBlock
use i name = CbToolUse (ToolCallId i) (OpName name) Null

res :: Text -> Text -> Bool -> ContentBlock
res i text = CbToolResult (ToolCallId i) [TrpText text]

none :: Set.Set ToolCallId
none = Set.empty

spec :: Spec
spec = describe "ToolTally" $ do
  describe "tallyOf" $ do
    it "counts a use and its ok result" $
      tallyOf none [use "a" "HARNESS_LIST"] [res "a" "[]" False]
        `shouldBe` ToolTally 1 0

    it "counts an is_error result as failed" $
      tallyOf none [use "a" "NO_SUCH_TOOL"] [res "a" "OpNotFound" True]
        `shouldBe` ToolTally 0 1

    it "pairs by cbId, so reversed results still find their use" $
      tallyOf none
        [use "a" "HARNESS_LIST", use "b" "NO_SUCH_TOOL"]
        [res "b" "OpNotFound" True, res "a" "[]" False]
        `shouldBe` ToolTally 1 1

    it "ignores a use with no result, and a result with no use" $ do
      tallyOf none [use "a" "HARNESS_LIST", use "b" "X"] [res "a" "[]" False]
        `shouldBe` ToolTally 1 0
      tallyOf none [use "a" "HARNESS_LIST"] [res "a" "[]" False, res "z" "x" False]
        `shouldBe` ToolTally 1 0

    it "does not count ASK_HUMAN or SHOW_HUMAN" $ do
      tallyOf none [use "a" "ASK_HUMAN"] [res "a" "Blue" False]
        `shouldBe` ToolTally 0 0
      tallyOf none [use "a" "SHOW_HUMAN"] [res "a" "shown" False]
        `shouldBe` ToolTally 0 0

    it "counts every other tool, whatever its name" $
      tallyOf none
        [use "a" "PING", use "b" "SETUP_REPO", use "c" "BIN_EXEC"]
        [res "a" "pong" False, res "b" "cloned" False, res "c" "out" False]
        `shouldBe` ToolTally 3 0

    it "skips an interrupted call entirely, and counts the calls beside it" $
      tallyOf (Set.singleton (ToolCallId "a"))
        [use "a" "PING", use "b" "FILE_READ"]
        [res "a" "PING was aborted by the user." True, res "b" "ok" False]
        `shouldBe` ToolTally 1 0

    it "does not skip a call just because its text mentions aborted" $
      tallyOf none [use "a" "SHELL_EXEC"] [res "a" "was aborted by the user." True]
        `shouldBe` ToolTally 0 1

    it "counts a non-zero exit as a failure and a zero exit as a success" $ do
      tallyOf none [use "a" "SHELL_EXEC"] [res "a" "out\n[exit code: 2]" False]
        `shouldBe` ToolTally 0 1
      tallyOf none [use "a" "SHELL_EXEC"] [res "a" "out\n[exit code: 0]" False]
        `shouldBe` ToolTally 1 0

    it "matches an exit annotation with trailing whitespace" $ do
      tallyOf none [use "a" "SHELL_EXEC"] [res "a" "boom\n[exit code: 7]\n" False]
        `shouldBe` ToolTally 0 1
      tallyOf none [use "a" "SHELL_EXEC"] [res "a" "boom\n[exit code: 7]  " False]
        `shouldBe` ToolTally 0 1

  describe "exitCodeAt" $ do
    it "reads the trailing bracket" $ do
      exitCodeAt "out\n[exit code: 2]" `shouldBe` Just 2
      exitCodeAt "[exit code: 0]" `shouldBe` Just 0
      exitCodeAt "out\n[exit code: 12]\n" `shouldBe` Just 12

    it "is Nothing when the text does not end with the bracket" $ do
      exitCodeAt "no code here" `shouldBe` Nothing
      exitCodeAt "[exit code: 2]\nand more after" `shouldBe` Nothing
      exitCodeAt "" `shouldBe` Nothing
      exitCodeAt "[exit code: ]" `shouldBe` Nothing
      exitCodeAt "[exit code: x]" `shouldBe` Nothing

  describe "withTally and tallyFromMeta" $ do
    it "writes nothing when the batch counted no call" $
      withTally (ToolTally 0 0) Map.empty `shouldBe` Map.empty

    it "keeps the map's other keys" $
      Map.lookup "other" (withTally (ToolTally 1 2) (Map.singleton "other" (String "x")))
        `shouldBe` Just (String "x")

    it "round-trips through tallyFromMeta" $
      property $ \(Positive a) (Positive b) ->
        tallyFromMeta (withTally (ToolTally a b) Map.empty)
          `shouldBe` if a + b == 0 then Nothing else Just (ToolTally a b)

    it "is total: anything malformed is Nothing" $ do
      tallyFromMeta Map.empty `shouldBe` Nothing
      tallyFromMeta (Map.singleton "toolCalls" (String "nope")) `shouldBe` Nothing
      tallyFromMeta (Map.singleton "toolCalls" (object ["ok" .= (1 :: Int)])) `shouldBe` Nothing
      tallyFromMeta (Map.singleton "toolCalls" (object ["ok" .= (1 :: Int), "failed" .= ("x" :: Text)])) `shouldBe` Nothing
      tallyFromMeta (Map.singleton "toolCalls" (object ["ok" .= (-1 :: Int), "failed" .= (0 :: Int)])) `shouldBe` Nothing
      tallyFromMeta (Map.singleton "toolCalls" (object ["ok" .= (1 :: Int), "failed" .= (2 :: Int), "extra" .= True]))
        `shouldBe` Just (ToolTally 1 2)

    it "reads a tally written by withTally, and nothing from a map without one" $ do
      tallyFromMeta (withTally (ToolTally 2 1) Map.empty) `shouldBe` Just (ToolTally 2 1)
      tallyFromMeta Map.empty `shouldBe` Nothing
