{-# LANGUAGE OverloadedStrings #-}
module Seal.TestHelpers.FakeCaps
  ( FakeCaps (..)
  , makeFakeCaps
  , getSent
  ) where

import Data.Functor (($>))
import Data.IORef (IORef, modifyIORef, newIORef, readIORef, writeIORef)
import Data.Text (Text)

import Seal.Channel.Caps (AskPrompt (..), ChannelCaps (..))
import Data.Default (def)

data FakeCaps = FakeCaps
  { fcSent   :: IORef [Text]
  , fcInputs :: IORef [Text]
  }

makeFakeCaps :: [Text] -> IO (FakeCaps, ChannelCaps)
makeFakeCaps inputs = do
  sentRef  <- newIORef []
  inputRef <- newIORef inputs
  let popPrompt AskPrompt{} = popQueue inputRef
      popSecret _prompt = popQueue inputRef
      caps = def
        { ccSend         = \t -> modifyIORef sentRef (t :)
        , ccShowHuman    = \t -> modifyIORef sentRef (t :)
        , ccPrompt       = popPrompt
        , ccPromptSecret = popSecret
  , ccStreaming    = True
        }
  pure (FakeCaps sentRef inputRef, caps)

popQueue :: IORef [Text] -> IO Text
popQueue inputRef = do
  queue <- readIORef inputRef
  case queue of
    []     -> fail "FakeCaps: scripted input queue exhausted"
    (x:xs) -> writeIORef inputRef xs $> x

getSent :: FakeCaps -> IO [Text]
getSent fc = reverse <$> readIORef (fcSent fc)
