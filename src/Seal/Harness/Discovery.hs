{-# LANGUAGE OverloadedStrings #-}
module Seal.Harness.Discovery
  ( DiscoverableWindow (..)
  , scanDiscoverableIO
  ) where

import Data.Text (Text)
import Data.Text qualified as T

import Seal.Handles.Harness (HarnessError)
import Seal.Harness.Tmux (TmuxRunner (..))

data DiscoverableWindow = DiscoverableWindow
  { dwTmuxCoord    :: Text
  , dwTitle        :: Text
  , dwFlavourHint  :: Maybe Text
  } deriving stock (Eq, Show)

scanDiscoverableIO :: TmuxRunner -> IO (Either HarnessError [DiscoverableWindow])
scanDiscoverableIO runner = do
  r <- runTmux runner ["list-windows", "-F", "#{window_id}:#{window_name}"]
  pure $ case r of
    Left e  -> Left e
    Right t -> Right (parseWindows t)

parseWindows :: Text -> [DiscoverableWindow]
parseWindows = mapMaybe parseLine . T.lines
  where
    parseLine ln =
      case T.breakOn ":" ln of
        (coord, rest)
          | T.null rest -> Nothing
          | otherwise ->
              let title = T.drop 1 rest
              in if "seal-" `T.isPrefixOf` title
                   then Nothing
                   else Just (DiscoverableWindow coord title (guessFlavour title))

guessFlavour :: Text -> Maybe Text
guessFlavour title
  | "claude"  `T.isInfixOf` T.toCaseFold title = Just "claude-code"
  | "codex"   `T.isInfixOf` T.toCaseFold title = Just "codex"
  | otherwise                                  = Nothing

mapMaybe :: (a -> Maybe b) -> [a] -> [b]
mapMaybe _ []     = []
mapMaybe f (x:xs) = case f x of
  Just y  -> y : mapMaybe f xs
  Nothing -> mapMaybe f xs