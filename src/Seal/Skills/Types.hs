{-# LANGUAGE OverloadedStrings #-}
module Seal.Skills.Types
  ( SkillId (..)
  , mkSkillId
  , isValidSkillId
  , skillIdText
  , skillIdSeparator
  , qualifiedSkillId
  , skillIdGroup
  , bareSkillIdText
  , Skill (..)
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import GHC.Generics (Generic)

import Seal.Core.Types (SessionId)

newtype SkillId = SkillId Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

isValidSkillId :: Text -> Bool
isValidSkillId t =
  not (T.null t)
    && T.head t /= '.'
    && not (T.isInfixOf "//" t)
    && T.last t /= '/'
    && T.all (`elem` chars) t
  where
    chars = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "_-/"

skillIdSeparator :: Char
skillIdSeparator = '/'

mkSkillId :: Text -> Either Text SkillId
mkSkillId t
  | isValidSkillId t = Right (SkillId t)
  | otherwise        = Left ("invalid skill id: " <> T.pack (show t))

qualifiedSkillId :: Maybe Text -> SkillId -> SkillId
qualifiedSkillId Nothing sid = sid
qualifiedSkillId (Just g) sid
  | T.null (T.strip g) = sid
  | otherwise = case mkSkillId (g <> T.singleton skillIdSeparator <> skillIdText sid) of
      Right fq -> fq
      Left _   -> sid

skillIdGroup :: SkillId -> Maybe Text
skillIdGroup (SkillId t) =
  case T.breakOn (T.singleton skillIdSeparator) t of
    (g, rest) | not (T.null rest) -> Just g
    _ -> Nothing

bareSkillIdText :: SkillId -> Text
bareSkillIdText (SkillId t) = snd (T.breakOnEnd (T.singleton skillIdSeparator) t)

skillIdText :: SkillId -> Text
skillIdText (SkillId t) = t

data Skill = Skill
  { skId          :: SkillId
  , skDescription :: Text
  , skBody        :: Text
  , skGroup       :: Maybe Text
  , skCreatedAt   :: UTCTime
  , skUpdatedAt   :: UTCTime
  , skSession     :: SessionId
  } deriving stock (Eq, Show, Generic)

instance ToJSON Skill
instance FromJSON Skill
