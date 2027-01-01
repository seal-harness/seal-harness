{-# LANGUAGE OverloadedStrings #-}
module Seal.Agent.Def.Types
  ( AgentDefId (..)
  , mkAgentDefId
  , isValidAgentDefId
  , bareAgentDefIdText
  , agentDefIdText
  , AgentDef (..)
  , sanitizeAgentTextField
  , sanitizeAgentDefFields
  , agentFieldCapSmall
  , agentFieldCapName
  ) where

import Data.Aeson
  ( FromJSON (..), ToJSON (..), object, withObject, (.:), (.:?), (.=) )
import Data.Aeson.Types (Value (..))
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.Vector qualified as V
import GHC.Generics (Generic)

import Seal.Core.Types (ModelId (..), OpName (..), SessionId)
import Seal.Security.Policy (AllowList (..))

newtype AgentDefId = AgentDefId Text
  deriving stock (Eq, Ord, Show)
  deriving newtype (ToJSON, FromJSON)

isValidAgentDefId :: Text -> Bool
isValidAgentDefId t =
  not (T.null t)
    && T.head t /= '.'
    && T.all (`elem` chars) t
  where
    chars = ['A' .. 'Z'] <> ['a' .. 'z'] <> ['0' .. '9'] <> "_-"

mkAgentDefId :: Text -> Either Text AgentDefId
mkAgentDefId t
  | isValidAgentDefId t = Right (AgentDefId t)
  | otherwise           = Left ("invalid agent def id: " <> T.pack (show t))

agentDefIdText :: AgentDefId -> Text
agentDefIdText (AgentDefId t) = t

bareAgentDefIdText :: AgentDefId -> Text
bareAgentDefIdText (AgentDefId t) =
  case T.breakOn "--" t of
    (_, rest) | not (T.null rest) -> T.drop 2 rest
    _ -> t

data AgentDef = AgentDef
  { adId        :: AgentDefId
  , adName      :: Text
  , adProvider  :: Text
  , adModel     :: ModelId
  , adSystem    :: Maybe Text
  , adTools     :: AllowList OpName
  , adGroup     :: Maybe Text
  , adRole      :: Maybe Text
  , adDescription :: Maybe Text
  , adAllowSpawn :: Maybe Bool
  , adCreatedAt :: UTCTime
  , adUpdatedAt :: UTCTime
  , adSession   :: SessionId
  } deriving stock (Eq, Show, Generic)

agentFieldCapSmall :: Int
agentFieldCapSmall = 256

agentFieldCapName :: Int
agentFieldCapName = 1024

-- | Catalog-fence tokens a def field must never carry (they would let a
-- def field forge or close the @\<available_agents\>@ /
-- @\<available_skills\>@ catalog block, or forge frontmatter fences on
-- re-encode).
agentFenceTokens :: [Text]
agentFenceTokens = ["</available_agents>", "</available_skills>", "---"]

sanitizeAgentTextField :: Int -> Text -> Text
sanitizeAgentTextField cap = truncateField cap . T.strip . replaceFences . stripControl . singleLine
  where
    singleLine = T.replace "\r" " " . T.replace "\n" " " . T.replace "\t" " "
    stripControl = T.filter (>= ' ')
    replaceFences t = foldl' (\acc tok -> T.replace tok "_" acc) t agentFenceTokens
    truncateField n txt
      | T.length txt <= n = txt
      | otherwise = T.take n txt <> "[...truncated]"

sanitizeAgentDefFields :: AgentDef -> AgentDef
sanitizeAgentDefFields d = d
  { adName        = sanitizeAgentTextField agentFieldCapName (adName d)
  , adProvider    = sanitizeAgentTextField agentFieldCapSmall (adProvider d)
  , adModel       = ModelId (sanitizeAgentTextField agentFieldCapSmall m)
  , adGroup       = sanitizeMaybe agentFieldCapSmall (adGroup d)
  , adRole        = sanitizeMaybe agentFieldCapSmall (adRole d)
  , adDescription = sanitizeMaybe agentFieldCapSmall (adDescription d)
  }
  where
    m = case adModel d of ModelId t -> t
    sanitizeMaybe cap = fmap (sanitizeAgentTextField cap)

allowListToValue :: AllowList OpName -> Value
allowListToValue AllowAll       = String "all"
allowListToValue (AllowOnly xs) = toJSON (map unOpNameText (Set.toList xs))
  where
    unOpNameText (OpName t) = t

allowListFromValue :: Value -> AllowList OpName
allowListFromValue (String "all") = AllowAll
allowListFromValue (Array xs)     = AllowOnly (Set.fromList [ OpName t | String t <- V.toList xs ])
allowListFromValue _               = AllowAll

instance ToJSON AgentDef where
  toJSON d = object
    [ "id"         .= adId d
    , "name"       .= adName d
    , "provider"   .= adProvider d
    , "model"      .= adModel d
    , "system"     .= adSystem d
    , "tools"      .= allowListToValue (adTools d)
    , "group"      .= adGroup d
    , "role"       .= adRole d
    , "description" .= adDescription d
    , "allow_spawn" .= adAllowSpawn d
    , "created_at" .= adCreatedAt d
    , "updated_at" .= adUpdatedAt d
    , "session"    .= adSession d
    ]

instance FromJSON AgentDef where
  parseJSON = withObject "AgentDef" $ \o -> AgentDef
    <$> o .:  "id"
    <*> o .:  "name"
    <*> o .:  "provider"
    <*> o .:  "model"
    <*> o .:? "system"
    <*> (allowListFromValue <$> o .: "tools")
    <*> o .:? "group"
    <*> o .:? "role"
    <*> o .:? "description"
    <*> o .:? "allow_spawn"
    <*> o .:  "created_at"
    <*> o .:  "updated_at"
    <*> o .:  "session"
