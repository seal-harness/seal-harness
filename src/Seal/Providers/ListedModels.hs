{-# LANGUAGE OverloadedStrings #-}
-- | The model names a provider really listed, remembered in memory per
-- provider name so every model picker can offer them, not only the screen
-- that ran the test. Only names are kept: never a key, never a response
-- body. Nothing is written to disk; a restart forgets them until the next
-- successful listing.
module Seal.Providers.ListedModels
  ( Listed (..)
  , ListedModels (..)
  , newListedModels
  , noListedModels
  , maxListedNames
  , capListed
  ) where

import Data.IORef (atomicModifyIORef', newIORef, readIORef)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Time (UTCTime, getCurrentTime)

import Seal.Core.Types (ModelId (..))

-- | One provider's last real listing.
data Listed = Listed
  { _listed_names :: ![Text]
    -- ^ In the provider's order, capped at 'maxListedNames'.
  , _listed_at    :: !UTCTime
  }
  deriving stock (Eq, Show)

-- | Where the gateway keeps the listings.
data ListedModels = ListedModels
  { lmRemember :: Text -> [ModelId] -> IO ()
    -- ^ Record a listing that came from the provider itself.
  , lmForget   :: Text -> IO ()
    -- ^ Drop a provider's listing, e.g. when the provider is removed.
  , lmRecall   :: IO (Map Text Listed)
  }

-- | The most names kept or sent for one provider. Hosted catalogues run to a
-- few hundred; more than this is not something a person scrolls through.
maxListedNames :: Int
maxListedNames = 500

-- | The names worth keeping, in the provider's order.
capListed :: [ModelId] -> [Text]
capListed = take maxListedNames . map (\(ModelId m) -> m)

-- | A fresh, empty store.
newListedModels :: IO ListedModels
newListedModels = do
  ref <- newIORef Map.empty
  pure ListedModels
    { lmRemember = \name models -> do
        now <- getCurrentTime
        let entry = Listed { _listed_names = capListed models, _listed_at = now }
        atomicModifyIORef' ref (\m -> (Map.insert name entry m, ()))
    , lmForget = \name -> atomicModifyIORef' ref (\m -> (Map.delete name m, ()))
    , lmRecall = readIORef ref
    }

-- | A store that remembers nothing, for wiring that never lists models.
noListedModels :: ListedModels
noListedModels = ListedModels
  { lmRemember = \_ _ -> pure ()
  , lmForget = \_ -> pure ()
  , lmRecall = pure Map.empty
  }
