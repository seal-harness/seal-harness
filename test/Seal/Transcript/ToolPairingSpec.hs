{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | Tool calls that never got a result are closed in the request sent to
-- the provider, so a turn that ended mid-tool cannot break later turns.
module Seal.Transcript.ToolPairingSpec (spec) where

import Data.Aeson (Value (Null))
import Data.List (nub)
import Data.Text (Text)
import Test.Hspec
import Test.QuickCheck

import Seal.Core.Types (OpName (..), ToolCallId (..))
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), pattern Message, ToolResultPart (..) )
import Seal.Transcript.ToolPairing

use :: Text -> ContentBlock
use i = CbToolUse (ToolCallId i) (OpName "ASK_HUMAN") Null

result :: Text -> ContentBlock
result i = CbToolResult (ToolCallId i) [TrpText "yes"] False

closed :: Text -> ContentBlock
closed i = CbToolResult (ToolCallId i) [TrpText unfinishedToolText] True

-- | Small conversations over a few ids: assistant messages with tool uses
-- (and text), user messages with results for some ids (each id at most
-- once per message) and text.
newtype Conv = Conv [Message] deriving stock (Show)

idPool :: [Text]
idPool = ["a", "b", "c"]

instance Arbitrary Conv where
  arbitrary = Conv <$> (chooseInt (0, 6) >>= \n -> vectorOf n msg)
    where
      msg = oneof [assistant, user]
      assistant = do
        ids <- sublistOf idPool
        txt <- elements [[], [CbText "thinking"]]
        pure (Message Assistant (txt <> map use ids))
      user = do
        ids <- sublistOf idPool
        txt <- elements [[], [CbText "hello"]]
        pure (Message User (map result ids <> txt))

-- | Paired conversations: every assistant tool use is answered right after.
newtype Paired = Paired [Message] deriving stock (Show)

instance Arbitrary Paired where
  arbitrary = Paired . concat <$> (chooseInt (0, 4) >>= \n -> vectorOf n turn)
    where
      turn = do
        ids <- sublistOf idPool
        extra <- elements [[], [CbText "and more"]]
        pure $ if null ids
          then [Message User [CbText "hi"], Message Assistant [CbText "hello"]]
          else [Message Assistant (map use ids), Message User (map result ids <> extra)]

-- | Every tool use id has exactly one result in the message right after its
-- assistant message, and that message is a user message.
allPaired :: [Message] -> Bool
allPaired = \case
  [] -> True
  (m : rest) ->
    let ids = nub [ i | CbToolUse i _ _ <- msgContent m ]
    in if msgRole m /= Assistant || null ids then allPaired rest else case rest of
         (n : _) | msgRole n == User ->
           all (\i -> length [ () | CbToolResult j _ _ <- msgContent n, j == i ] == 1) ids
             && allPaired rest
         _ -> False

spec :: Spec
spec = describe "Seal.Transcript.ToolPairing" $ do
  it "a conversation ending in an open tool use gets an error result after it" $
    closeOpenToolCalls [Message User [CbText "go"], Message Assistant [use "a"]]
      `shouldBe` [Message User [CbText "go"], Message Assistant [use "a"], Message User [closed "a"]]

  it "the next user message gets the missing results first, before its text" $
    closeOpenToolCalls [Message Assistant [use "a", use "b"], Message User [result "a", CbText "hello"]]
      `shouldBe` [Message Assistant [use "a", use "b"], Message User [result "a", closed "b", CbText "hello"]]

  it "an assistant line after the open tool use gets a user message inserted before it" $
    closeOpenToolCalls [Message Assistant [use "a"], Message Assistant [CbText "the turn failed"], Message User [CbText "hi"]]
      `shouldBe` [ Message Assistant [use "a"], Message User [closed "a"]
                 , Message Assistant [CbText "the turn failed"], Message User [CbText "hi"] ]

  it "every tool use has exactly one result in the next message" $
    property $ \(Conv ms) -> allPaired (closeOpenToolCalls ms)

  it "is idempotent" $
    property $ \(Conv ms) -> closeOpenToolCalls (closeOpenToolCalls ms) === closeOpenToolCalls ms

  it "leaves an already-paired conversation unchanged" $
    property $ \(Paired ms) -> closeOpenToolCalls ms === ms
