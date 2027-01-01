{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.WatchPersist
  ( saveWatchMap
  , loadWatchMap
  ) where

import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import System.Directory (doesFileExist)

import Katip (Severity (..))
import Seal.Channels.Chat.Types (ConversationKey (..))
import Seal.Logging.Global (globalLogIO)
import Seal.Util.AtomicJson (saveJsonAtomic)
import Seal.Util.StrictIO (decodeFileStrict)

data WatchWire = WatchWire
  { wwKey     :: ConversationKey
  , wwEnabled :: Bool
  }

instance A.ToJSON WatchWire where
  toJSON w = A.object
    [ "key"     A..= ckToJSON (wwKey w)
    , "enabled" A..= wwEnabled w
    ]
    where
      ckToJSON (ConversationKey ch cv) = A.object
        [ "channel" A..= ch
        , "conv"    A..= cv
        ]

instance A.FromJSON WatchWire where
  parseJSON = A.withObject "WatchWire" $ \o -> do
    keyVal <- o A..: "key"
    enabled <- o A..: "enabled"
    case keyVal of
      A.Object ko ->
        case (asText (KeyMap.lookup (Key.fromText "channel") ko),
              asText (KeyMap.lookup (Key.fromText "conv") ko)) of
          (Just ch, Just cv) -> pure (WatchWire (ConversationKey ch cv) enabled)
          _ -> fail "missing channel or conv field"
      _ -> fail "key is not an object"
    where
      asText (Just (A.String t)) = Just t
      asText _ = Nothing

saveWatchMap :: FilePath -> Map ConversationKey Bool -> IO ()
saveWatchMap path m =
  saveJsonAtomic path (A.encode (map (uncurry WatchWire) (Map.toList m)))

loadWatchMap :: FilePath -> IO (Maybe (Map ConversationKey Bool))
loadWatchMap path = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      mWires <- decodeFileStrict path :: IO (Maybe [WatchWire])
      case mWires of
        Nothing -> do
          globalLogIO WarningS "could not parse watch_state.json; using empty watch state"
          pure Nothing
        Just ws ->
          pure (Just (Map.fromList [ (wwKey w, wwEnabled w) | w <- ws ]))