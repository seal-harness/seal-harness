{-# LANGUAGE OverloadedStrings #-}
module Seal.Tabs.Wizard
  ( AttachTarget (..)
  , WizardState (..)
  , WizardReply (..)
  , buildWizard
  , handleReply
  ) where

import Data.Char (isDigit)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Handles.Tab (TabKind, TabIndex, mkTabIndex, tabIndexToInt)
import Seal.Tabs.Types (TabRef)

data AttachTarget = AttachTarget
  { atLabel :: Text
  , atRef   :: TabRef
  } deriving stock (Eq, Show)

data WizardState = WizardState
  { wsTargets :: [(TabIndex, AttachTarget)]
  , wsKind    :: TabKind
  } deriving stock (Eq, Show)

data WizardReply
  = WizardAttach TabRef
  | WizardCancel
  | WizardSlash Text
  deriving stock (Eq, Show)

buildWizard :: TabKind -> [AttachTarget] -> WizardState
buildWizard kind targets =
  WizardState
    { wsTargets = zip (map mkIdx [1..]) targets
    , wsKind    = kind
    }
  where
    mkIdx n = case mkTabIndex n of
      Right i -> i
      Left _  -> error ("buildWizard: target index out of range (n=" <> show n <> ")")

handleReply :: WizardState -> Text -> Either Text WizardReply
handleReply ws reply
  | T.null reply             = Left "empty reply"
  | T.head reply == '/'      = Right (WizardSlash (T.drop 1 reply))
  | T.all isDigit reply &&
    T.length reply <= 2      =
      case mkTabIndex (read (T.unpack reply)) of
        Right idx
          | tabIndexToInt idx == 0 -> Right WizardCancel
          | otherwise -> case lookup idx (wsTargets ws) of
              Just t  -> Right (WizardAttach (atRef t))
              Nothing -> Left "no such target"
        Left _ -> Left "no such target"
  | otherwise                = Left "not a number (or '/command')"