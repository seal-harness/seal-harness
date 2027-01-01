{-# LANGUAGE OverloadedStrings #-}
{-# OPTIONS_GHC -Wno-orphans #-}
{-# LANGUAGE PatternSynonyms #-}
module Seal.TestHelpers.Arbitrary () where

import Data.Aeson (Value (..))
import Data.Either (fromRight)
import Data.List (intercalate)
import Data.Set qualified as Set
import Data.Text (Text, pack)
import Data.Time (UTCTime (..), fromGregorian, secondsToDiffTime)
import Test.QuickCheck

import Seal.Core.Paging (PageParams (..))
import Seal.Core.Types (ModelId (..), OpName (..), ProviderId (..), SessionId, mkSessionId, mkSystemSessionId, ToolCallId (..))
import Seal.Providers.Class
  ( CompletionResponse (..), ContentBlock (..), Message, pattern Message
  , Role (..), StopReason (..), Usage (..), ToolChoice (..)
  , ToolDefinition (..), ToolResultPart (..) )
import Seal.Transcript.Entries (EnvelopeDelta (..))
import Seal.Memory.Path (MemoryPath (..), mkMemoryPath)
import Seal.Skills.Types (Skill (..), SkillId (..), mkSkillId)
import Seal.Agent.Def.Types (AgentDef (..), AgentDefId (..), mkAgentDefId)
import Seal.Security.Policy (AllowList (..))

instance Arbitrary ToolCallId where
  arbitrary = ToolCallId . pack <$> arbitrary

instance Arbitrary OpName where
  arbitrary = OpName . pack <$> arbitrary

instance Arbitrary ProviderId where
  arbitrary = ProviderId . pack <$> arbitrary

instance Arbitrary ModelId where
  arbitrary = ModelId . pack <$> arbitrary

genSessionId :: Gen SessionId
genSessionId = do
  c  <- elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'])
  cs <- boundedList (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> "_-"))
  pure (fromRight (mkSystemSessionId "x") (mkSessionId (pack (c : cs))))

genBoundedText :: Gen Text
genBoundedText = do
  n <- chooseInt (0, 64)
  pack <$> vectorOf n (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> " .,!?" <> "-_"))

boundedList :: Gen a -> Gen [a]
boundedList g = do
  n <- chooseInt (0, 8)
  vectorOf n g

instance Arbitrary Text where
  arbitrary = genBoundedText

instance Arbitrary PageParams where
  arbitrary = do
    floor'   <- chooseInt (1, 200)
    ceiling' <- (floor' +) <$> chooseInt (0, 400)
    coeff    <- choose (0, 100 :: Double)
    pure (PageParams floor' ceiling' coeff)

instance Arbitrary Role where
  arbitrary = elements [User, Assistant]

instance Arbitrary ToolResultPart where
  arbitrary = TrpText . pack <$> arbitrary

instance Arbitrary ContentBlock where
  arbitrary = oneof
    [ CbText . pack <$> arbitrary
    , CbToolUse <$> arbitrary <*> arbitrary <*> pure Null
    , CbToolResult <$> arbitrary <*> boundedList arbitrary <*> arbitrary
    ]

instance Arbitrary Message where
  arbitrary = Message <$> arbitrary <*> boundedList arbitrary

instance Arbitrary Usage where
  arbitrary = Usage <$> arbitrary <*> arbitrary

instance Arbitrary StopReason where
  arbitrary = oneof
    [ pure StopEnd
    , pure StopToolUse
    , pure StopMaxTokens
    , StopOther . pack <$> arbitrary
    ]

instance Arbitrary CompletionResponse where
  arbitrary = CompletionResponse <$> arbitrary <*> arbitrary <*> arbitrary

instance Arbitrary ToolDefinition where
  arbitrary = ToolDefinition <$> arbitrary <*> arbitrary <*> pure Null

instance Arbitrary ToolChoice where
  arbitrary = elements [ToolAuto, ToolNone]

instance Arbitrary EnvelopeDelta where
  arbitrary = EnvelopeDelta
    <$> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary

instance Arbitrary UTCTime where
  arbitrary = do
    year  <- chooseInt (2020, 2030)
    month <- chooseInt (1, 12)
    day   <- chooseInt (1, 28)
    secs  <- chooseInt (0, 86399)
    pure (UTCTime (fromGregorian (fromIntegral year) month day)
                  (secondsToDiffTime (fromIntegral secs)))

instance Arbitrary MemoryPath where
  arbitrary = do
    n  <- chooseInt (1, 3)
    segs <- vectorOf n genPathSegment
    let pathText = pack (intercalate "/" segs)
    pure (fromRight (MemoryPath "x") (mkMemoryPath pathText))
    where
      genPathSegment = do
        c  <- elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'])
        cs <- listOf (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> "_-"))
        pure (c : cs)

instance Arbitrary SkillId where
  arbitrary = do
    bare <- genBareId
    oneof
      [ pure (fromRight (SkillId "x") (mkSkillId (pack bare)))
      , do g <- genBareId
           pure (fromRight (SkillId "x") (mkSkillId (pack (g <> "/" <> bare))))
      ]
    where
      genBareId = do
        c  <- elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'])
        cs <- listOf (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> "_-"))
        pure (c : cs)

instance Arbitrary Skill where
  arbitrary = Skill
    <$> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> genSessionId

instance Arbitrary AgentDefId where
  arbitrary = do
    c  <- elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'])
    cs <- listOf (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> "_-"))
    pure (fromRight (AgentDefId "x") (mkAgentDefId (pack (c : cs))))

instance (Ord a, Arbitrary a) => Arbitrary (AllowList a) where
  arbitrary = oneof
    [ pure AllowAll
    , AllowOnly . Set.fromList <$> boundedList arbitrary
    ]

instance Arbitrary AgentDef where
  arbitrary = AgentDef
    <$> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> arbitrary
    <*> genSessionId
