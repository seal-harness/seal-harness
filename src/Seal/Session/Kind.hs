{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.Kind
  ( HarnessFlavour (..)
  , mkHCustom
  , HarnessSpec (..)
  , ProviderSpec (..)
  , SessionKind (..)
  ) where

import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

import Seal.Harness.Id (HarnessId)
import Seal.Harness.Tmux (TmuxIdent)

-- | The known harness flavours + a smart-constructed 'HCustom' that rejects
-- path separators (a custom-tool launch command must not smuggle a path).
data HarnessFlavour
  = HfClaudeCode
  | HfCodex
  | HfGeneric
  | HCustom Text
  deriving stock (Eq, Show, Generic)

mkHCustom :: Text -> Either Text HarnessFlavour
mkHCustom t
  | T.null t              = Left "custom harness flavour is empty"
  | T.head t == '-'       = Left "custom harness flavour must not start with '-'"
  | T.any isPathSep t     = Left "custom harness flavour must not contain path separators"
  | not (T.all validChar t) = Left "custom harness flavour has invalid characters"
  | otherwise             = Right (HCustom t)
  where
    isPathSep c = c == '/' || c == '\\'
    validChar c = c `Set.member` flavourChars
    flavourChars = Set.fromList
      $ ['A'..'Z'] <> ['a'..'z'] <> ['0'..'9'] <> "_.-+:@"

data HarnessSpec = HarnessSpec
  { hsFlavour     :: HarnessFlavour
  , hsTmuxSession :: TmuxIdent
  , hsCwd         :: Maybe FilePath
  , hsArgs        :: [Text]
  , hsDurableId   :: Maybe HarnessId
  } deriving stock (Eq, Show)

data ProviderSpec = ProviderSpec
  { psProvider :: Text
  , psModel    :: Text
  } deriving stock (Eq, Show)

data SessionKind
  = SkProvider ProviderSpec
  | SkHarness HarnessSpec
  deriving stock (Eq, Show)

