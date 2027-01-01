{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Cursor.Persist
  ( saveCursorMap
  , loadCursorMap
  ) where

import Data.Aeson qualified as A
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import System.Directory (doesFileExist)

import Katip (Severity (..))
import Seal.Core.Types (mkSessionId, sessionIdText)
import Seal.Harness.Id (parseHarnessId, harnessIdToText)
import Seal.Logging.Global (globalLogIO)
import Seal.Tabs.Types (TabRef (..))
import Seal.Util.AtomicJson (saveJsonAtomic)
import Seal.Util.StrictIO (decodeFileStrict)

data CursorWire = CursorWire
  { cwKey :: (Text, Text)
  , cwRef :: TabRef
  }

instance A.ToJSON CursorWire where
  toJSON cw = A.object
    [ "key" A..= cwKey cw
    , "ref" A..= cwRef cw
    ]

instance A.FromJSON CursorWire where
  parseJSON = A.withObject "CursorWire" $ \o -> CursorWire
    <$> o A..: "key"
    <*> o A..: "ref"

saveCursorMap :: FilePath -> Map (Text, Text) TabRef -> IO ()
saveCursorMap path m =
  saveJsonAtomic path (A.encode (map (uncurry CursorWire) (Map.toList m)))

loadCursorMap :: FilePath -> IO (Maybe (Map (Text, Text) TabRef))
loadCursorMap path = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      mWires <- decodeFileStrict path :: IO (Maybe [CursorWire])
      case mWires of
        Nothing -> do
          globalLogIO WarningS "could not parse cursors.json; using empty cursor store"
          pure Nothing
        Just ws -> pure (Just (filterValid (Map.fromList [ (cwKey w, cwRef w) | w <- ws ])))

filterValid :: Map (Text, Text) TabRef -> Map (Text, Text) TabRef
filterValid = Map.filter validRef
  where
    validRef (BoundSession sid) = case mkSessionId (sessionIdText sid) of Right _ -> True; Left _ -> False
    validRef (BoundHarness hid) = case parseHarnessId (harnessIdToText hid) of Right _ -> True; Left _ -> False