{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}
module Seal.Skills.Builtins
  ( builtinSkills
  , builtinSkillMap
  , lookupBuiltinSkill
  , builtinSkillIds
  ) where

import Data.FileEmbed (embedFile)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime (..))
import Data.Time.Calendar (fromGregorian)
import Data.Time.Clock (secondsToDiffTime)
import Language.Haskell.TH.Syntax (qAddDependentFile)

import Seal.Skills.Codec (decodeSkill)
import Seal.Skills.Types (Skill (..), SkillId, qualifiedSkillId)

builtinStamp :: UTCTime
builtinStamp = UTCTime (fromGregorian 2026 7 24) (secondsToDiffTime 0)

builtinRaw :: [(Text, Text, Text)]
builtinRaw =
  [ ( "seal-usage"
    , TE.decodeUtf8 $(do
          qAddDependentFile "config/skills/core/seal-usage.md"
          embedFile "config/skills/core/seal-usage.md")
    , "core"
   )
 , ( "codegraph"
   , TE.decodeUtf8 $(do
         qAddDependentFile "config/skills/core/codegraph.md"
         embedFile "config/skills/core/codegraph.md")
   , "core"
    )
  ]

builtinSkills :: [Skill]
builtinSkills = mapMaybe decodeAndStamp builtinRaw
  where
    decodeAndStamp (_expectedId, raw, group) =
      case decodeSkill raw of
        Nothing    -> Nothing
        Just skill ->
          let stamped = skill
                { skCreatedAt = builtinStamp
                , skUpdatedAt = builtinStamp
                , skGroup     = Just group
                }
          in Just stamped
                { skId = qualifiedSkillId (Just "user") (qualifiedSkillId (skGroup stamped) (skId stamped))
                }

builtinSkillMap :: Map SkillId Skill
builtinSkillMap = Map.fromList [(skId s, s) | s <- builtinSkills]

builtinSkillIds :: [SkillId]
builtinSkillIds = map skId builtinSkills

lookupBuiltinSkill :: SkillId -> Maybe Skill
lookupBuiltinSkill sid = Map.lookup sid builtinSkillMap
