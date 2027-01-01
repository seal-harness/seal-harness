{-# LANGUAGE OverloadedStrings #-}
module Seal.Memory.Embedding
  ( EmbeddingBackend (..)
  , SearchResult (..)
  , nullEmbeddingBackend
  ) where

import Data.Text (Text)

data SearchResult = SearchResult
  { srPath    :: Text
  , srContent :: Text
  , srScore   :: Double
  } deriving stock (Eq, Show)

data EmbeddingBackend = EmbeddingBackend
  { ebIndex       :: FilePath -> Text -> IO ()
  , ebUnindex     :: FilePath -> IO ()
  , ebSearch      :: Text -> Int -> IO [SearchResult]
  , ebBackendName :: Text
  }

nullEmbeddingBackend :: EmbeddingBackend
nullEmbeddingBackend = EmbeddingBackend
  { ebIndex       = \_ _ -> pure ()
  , ebUnindex     = \_   -> pure ()
  , ebSearch      = \_ _ -> pure []
  , ebBackendName = "null"
  }