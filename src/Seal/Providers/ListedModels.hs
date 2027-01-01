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

data Listed = Listed
  { _listed_names :: ![Text]
  , _listed_at    :: !UTCTime
  }
  deriving stock (Eq, Show)

data ListedModels = ListedModels
  { lmRemember :: Text -> [ModelId] -> IO ()
  , lmForget   :: Text -> IO ()
  , lmRecall   :: IO (Map Text Listed)
  }

maxListedNames :: Int
maxListedNames = 500

capListed :: [ModelId] -> [Text]
capListed = take maxListedNames . map (\(ModelId m) -> m)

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

noListedModels :: ListedModels
noListedModels = ListedModels
  { lmRemember = \_ _ -> pure ()
  , lmForget = \_ -> pure ()
  , lmRecall = pure Map.empty
  }
