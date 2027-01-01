{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.TelegramCommands
  ( BotCommand (..)
  , sanitizeTelegramName
  , telegramMenuCommands
  , commandsPayload
  , registerWithRetry
  , maxMenuCommands
  , maxCommandNameLength
  , maxDescriptionLength
  ) where

import Control.Concurrent (threadDelay)
import Control.Monad (when)
import Data.Char (isAsciiLower, isDigit)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T

import Data.Aeson (Value, (.=))
import Data.Aeson qualified as A

import Seal.Channels.Chat.HttpClient (CommandJson (..))

data BotCommand = BotCommand
  { bcName        :: !Text
  , bcDescription :: !Text
  } deriving stock (Eq, Show)

maxMenuCommands :: Int
maxMenuCommands = 100

maxCommandNameLength :: Int
maxCommandNameLength = 32

maxDescriptionLength :: Int
maxDescriptionLength = 256

sanitizeTelegramName :: Text -> Text
sanitizeTelegramName =
    T.take maxCommandNameLength
      . trimUnderscores
      . collapseUnderscores
      . T.filter keep
      . T.map dashToUnderscore
      . T.toCaseFold
  where
    dashToUnderscore '-' = '_'
    dashToUnderscore c   = c
    keep c = isAsciiLower c || isDigit c || c == '_'

    collapseUnderscores = T.pack . go . T.unpack
      where
        go (a : b : rest)
          | a == '_' && b == '_' = go (b : rest)
        go (c : rest) = c : go rest
        go []         = []

    trimUnderscores = T.dropWhile (== '_') . T.dropWhileEnd (== '_')

-- | Build the menu: @help@, then the registry (in registry order), then
-- @bg@ and @watch@.
--
-- Registry names are sanitised ('sanitizeTelegramName'); entries that
-- sanitise to nothing, or to a single character, are dropped. A one-character
-- entry would shadow the terse @\/0@–@\/z@ tab grammar (the @\/N@ focus\/inject
-- commands), so it must never be offered in the menu. Duplicates are dropped
-- first-wins, and the list is capped at 'maxMenuCommands' by truncating the
-- tail.
--
-- @telegramMenuCommands []@ is @[help, bg, watch]@: the built-in entries are
-- part of the menu, never appended by 'commandsPayload'.
telegramMenuCommands :: [CommandJson] -> [BotCommand]
telegramMenuCommands registry =
    take maxMenuCommands (dedupe candidates)
  where
    candidates =
      [ BotCommand "help" "Show available commands" ]
        <> fromRegistry
        <> [ BotCommand "bg" "Run a prompt in a background session"
           , BotCommand "watch" "Toggle tab notifications" ]

    fromRegistry =
      [ BotCommand (sanitizeTelegramName (cjName cj))
                   (T.take maxDescriptionLength (cjSynopsis cj))
      | cj <- registry
      ]

    keepCommand b =
      let n = bcName b in not (T.null n) && T.length n > 1

    dedupe = reverse . snd . foldl' step (Set.empty, [])

    step (seen, acc) b
      | not (keepCommand b)        = (seen, acc)
      | Set.member (bcName b) seen = (seen, acc)
      | otherwise = (Set.insert (bcName b) seen, b : acc)

commandsPayload :: [BotCommand] -> Value
commandsPayload cmds = A.object
  [ "commands" .= [ A.object
      [ "command"     .= bcName c
      , "description" .= bcDescription c
      ] | c <- cmds ]
  ]

registerWithRetry
  :: Int
  -> Int
  -> IO (Either Text [CommandJson])
  -> ([BotCommand] -> IO (Either Text ()))
  -> IO (Either Text ())
registerWithRetry attempts delayUs fetch register = go (max 1 attempts)
  where
    go :: Int -> IO (Either Text ())
    go remaining = do
      eCmds <- fetch
      eResult <- case eCmds of
        Left e   -> pure (Left e)
        Right cs -> register (telegramMenuCommands cs)
      case eResult of
        Right () -> pure (Right ())
        Left e
          | remaining <= 1 -> pure (Left e)
          | otherwise -> do
              when (delayUs > 0) (threadDelay delayUs)
              go (remaining - 1)
