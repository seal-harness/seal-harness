{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Handles.Harness
  ( HarnessStatus (..)
  , HarnessError (..)
  , HarnessHandle (..)
  , noOpHarnessHandle
  , stripAnsi
  , stripControl
  ) where

import Data.Aeson (FromJSON, ToJSON)
import Data.Char (isControl)
import Data.Text (Text)
import Data.Text qualified as T
import GHC.Generics (Generic)

data HarnessStatus
  = HsIdle | HsThinking | HsAwaitingInput | HsExited | HsOrphaned
  deriving stock (Eq, Show, Generic)
  deriving anyclass (ToJSON, FromJSON)

data HarnessError
  = HeSpawnFailed Text
  | HeCaptureFailed Text
  | HeStopFailed Text
  | HeNotFound Text
  | HeTmuxMissing
  deriving stock (Eq, Show)

data HarnessHandle = HarnessHandle
  { hhSend     :: Text -> IO (Either HarnessError ())
  , hhReceive  :: IO (Either HarnessError [Text])
  , hhSnapshot :: IO (Either HarnessError Text)
  , hhStatus   :: IO (Either HarnessError HarnessStatus)
  , hhStop     :: IO (Either HarnessError ())
  }

noOpHarnessHandle :: HarnessHandle
noOpHarnessHandle = HarnessHandle
  { hhSend     = \_ -> pure (Right ())
  , hhReceive  = pure (Right [])
  , hhSnapshot = pure (Right "")
  , hhStatus   = pure (Right HsIdle)
  , hhStop     = pure (Right ())
  }

stripAnsi :: Text -> Text
stripAnsi = T.unfoldr go
  where
    go s
      | T.null s = Nothing
      | T.head s == '\x1b' = case T.uncons s of
          Just ('\x1b', s1)
            | Just ('[', s2) <- T.uncons s1 ->
                let rest = dropCsi s2
                in go rest
            | otherwise -> go s1
          _ -> Nothing
      | otherwise = Just (T.head s, T.tail s)

    dropCsi s =
      let afterParams = T.dropWhile (\c -> c >= '\x30' && c <= '\x3f') s
          afterInter  = T.dropWhile (\c -> c >= '\x20' && c <= '\x2f') afterParams
      in case T.uncons afterInter of
           Just (_final, rest) -> rest
           Nothing             -> T.empty

stripControl :: Text -> Text
stripControl = T.filter (not . isControl)