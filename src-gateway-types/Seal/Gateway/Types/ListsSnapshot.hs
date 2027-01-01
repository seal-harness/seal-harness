{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.Types.ListsSnapshot
  ( ListsSnapshotWire (..)
  ) where

import Data.Aeson (ToJSON (..), object, (.=))
import Data.Aeson qualified as A
import Data.Text (Text)
import GHC.Generics (Generic)

data ListsSnapshotWire = ListsSnapshotWire
  { lswTabs             :: [A.Value]
  , lswRecentSessions   :: [A.Value]
  , lswTabSessions      :: [A.Value]
  , lswThinkingSessionIds :: [Text]
  , lswWorkingSessionIds :: [Text]
  , lswNeedsYouSessionIds :: [Text]
  , lswFailedSessionIds :: [Text]
  } deriving stock (Eq, Show, Generic)

instance ToJSON ListsSnapshotWire where
  toJSON s = object
    [ "tabs"             .= lswTabs s
    , "recentSessions"   .= lswRecentSessions s
    , "tabSessions"      .= lswTabSessions s
    , "thinkingSessionIds" .= lswThinkingSessionIds s
    , "workingSessionIds" .= lswWorkingSessionIds s
    , "needsYouSessionIds" .= lswNeedsYouSessionIds s
    , "failedSessionIds" .= lswFailedSessionIds s
    ]