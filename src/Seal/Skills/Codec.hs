{-# LANGUAGE OverloadedStrings #-}
module Seal.Skills.Codec
  ( encodeSkill
  , decodeSkill
  ) where

import Data.Either (fromRight)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime (..))
import Data.Time.Calendar (fromGregorian)
import Data.Time.Clock (secondsToDiffTime)
import Data.Time.Format (defaultTimeLocale, formatTime, parseTimeM)

import Seal.Core.Types (mkSessionId, mkSystemSessionId, sessionIdText)
import Seal.Skills.Types (Skill (..), mkSkillId, bareSkillIdText)
import Seal.Store.Markdown (decodeDoc, encodeDoc, fmLookup)

encodeSkill :: Skill -> Text
encodeSkill s = encodeDoc fm (skBody s)
  where
    fm = Map.fromList $
      [ ("id", bareSkillIdText (skId s))
      , ("description", skDescription s)
      , ("created_at", isoTime (skCreatedAt s))
      , ("updated_at", isoTime (skUpdatedAt s))
      , ("session", sessionIdText (skSession s))
      ] ++ maybe [] (\g -> [("group", g)]) (skGroup s)

decodeSkill :: Text -> Maybe Skill
decodeSkill content =
  case decodeDoc content of
    (fm, body) -> do
      sidT <- fmLookup "id" fm
      sid  <- either (const Nothing) Just (mkSkillId sidT)
      Just Skill
        { skId = sid
        , skDescription = fromMaybe "" (fmLookup "description" fm)
        , skBody = body
        , skGroup = fmLookup "group" fm
        , skCreatedAt = parseTime (fmLookup "created_at" fm)
        , skUpdatedAt = parseTime (fmLookup "updated_at" fm)
        , skSession = fromRight (mkSystemSessionId "unknown") (mkSessionId (fromMaybe "unknown" (fmLookup "session" fm)))
        }

isoTime :: UTCTime -> Text
isoTime = T.pack . formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ"

parseTime :: Maybe Text -> UTCTime
parseTime Nothing    = epochZero
parseTime (Just raw) = fromMaybe epochZero (parseTimeM True defaultTimeLocale "%Y-%m-%dT%H:%M:%SZ" (T.unpack raw))

epochZero :: UTCTime
epochZero = UTCTime (fromGregorian 1970 1 1) (secondsToDiffTime 0)
