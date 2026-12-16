{-# LANGUAGE OverloadedStrings #-}
{-# OPTIONS_GHC -Wno-orphans #-}
{-# LANGUAGE PatternSynonyms #-}
-- | Shared 'Arbitrary' instances for the 'Seal.Core.Types' newtypes and the
-- provider-agnostic message model.
--
-- Import this module in any test suite that needs to generate values of
-- these types. Having a single source of truth avoids duplicate-instance
-- errors when multiple spec modules are compiled into the same test binary.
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

-- | 'Data.Text.Text' wrapper around an arbitrary 'String'. Generates a small
-- alphabet of printable characters; no newlines (so a generated value is a
-- single line).
-- | A safe 'SessionId' generator producing valid ids ([A-Za-z0-9_-]+,
-- non-empty, no leading dot). Uses 'mkSessionId' (not the raw
-- constructor, which is locked down).
genSessionId :: Gen SessionId
genSessionId = do
  c  <- elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'])
  cs <- boundedList (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> "_-"))
  pure (fromRight (mkSystemSessionId "x") (mkSessionId (pack (c : cs))))

-- | 0-64 printable characters, no newlines.
--
-- Bounded on purpose. QuickCheck's size parameter grows with the number of
-- successful tests (0->100 by default), so a bare 'listOf' makes every
-- generated value longer as a run proceeds. That is harmless for one string
-- but not when the string is nested: 'Message' nests lists inside lists, and
-- the levels multiply. With an unbounded generator a @[Message]@ averaged
-- 7 MB of text at size 100, which made a one-line property
-- (@appendMessages written new === written <> new@) take ~6 s and allocate
-- tens of GB. See docs/test-suite-time-audit-2026-12-14.md.
--
-- A 'chooseInt' rather than 'resize' keeps the bound absolute: a spec cannot
-- reintroduce the blow-up with @resize 200 arbitrary@. Specs that genuinely
-- need long values ask for them explicitly (e.g. @resize 50 genLines@ in
-- 'Seal.Text.LineFileSpec').
genBoundedText :: Gen Text
genBoundedText = do
  n <- chooseInt (0, 64)
  pack <$> vectorOf n (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> " .,!?" <> "-_"))

-- | 0-8 elements. For the lists that nest inside composite generators, so
-- that @Message > [ContentBlock] > [ToolResultPart]@ stays small however far
-- QuickCheck's size parameter grows.
boundedList :: Gen a -> Gen [a]
boundedList g = do
  n <- chooseInt (0, 8)
  vectorOf n g

instance Arbitrary Text where
  arbitrary = genBoundedText

-- | 'Seal.Core.Paging.PageParams' under the invariants
-- (1 <= ppFloor <= ppCeiling, ppCoeff >= 0).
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

-- | A bounded 'UTCTime' generator: a day in 2020-2030 + a time-of-day in
-- [0, 24h). Keeps generated entries ordered-ish and avoids overflow.
instance Arbitrary UTCTime where
  arbitrary = do
    year  <- chooseInt (2020, 2030)
    month <- chooseInt (1, 12)
    day   <- chooseInt (1, 28)
    secs  <- chooseInt (0, 86399)
    pure (UTCTime (fromGregorian (fromIntegral year) month day)
                  (secondsToDiffTime (fromIntegral secs)))

-- | A 'MemoryPath' generator producing valid hierarchical paths (1-3
-- segments, each [A-Za-z0-9_-]+, non-empty, no leading dot).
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

-- | A 'SkillId' generator producing valid ids ([A-Za-z0-9_\/-]+, non-empty,
-- no leading dot, no double\/trailing slash). May include a single forward
-- slash separator for a group-qualified id.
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

-- | An 'AgentDefId' generator producing valid ids ([A-Za-z0-9_-]+, non-empty).
instance Arbitrary AgentDefId where
  arbitrary = do
    c  <- elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'])
    cs <- listOf (elements (['a'..'z'] <> ['A'..'Z'] <> ['0'..'9'] <> "_-"))
    pure (fromRight (AgentDefId "x") (mkAgentDefId (pack (c : cs))))

-- | An 'AllowList a' generator: half 'AllowAll', half a small 'AllowOnly'
-- set (kept small to avoid huge generated defs). Needs 'Ord' for 'Set.fromList'.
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
