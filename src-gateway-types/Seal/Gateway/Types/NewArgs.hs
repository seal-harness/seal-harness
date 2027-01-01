{-# LANGUAGE OverloadedStrings #-}
-- | Pure, channel-agnostic pieces of the @\/new@ command, shared between the
-- main library (@Seal.Command.New@) and the gateway-API chat channels
-- (@seal-chat-channels@), which cannot import the main library.
--
-- Two things live here:
--
-- * 'NewArgs' and its parser — the @-p@\/@-m@\/@-r@\/@-b@ flags of @\/new@. The
--   chat-channel loop parses the same flags as the CLI/web registry, so the
--   parser must be shared rather than re-implemented (handoff §4 item 9:
--   "reuse it, do not re-parse by hand").
-- * 'renderNewSessionConfirmation' — the one-line confirmation naming the new
--   session, the old session, and the resume hint. Extracted so the chat loop
--   and 'Seal.Command.New.renderNewConfirmation' emit byte-identical text.
module Seal.Gateway.Types.NewArgs
  ( NewArgs (..)
  , parseNewArgs
  , emptyNewArgs
  , renderNewSessionConfirmation
  ) where

import Data.Text (Text)
import Data.Text qualified as T

data NewArgs = NewArgs
  { naProvider :: Maybe Text
  , naModel    :: Maybe Text
  , naRepo     :: Maybe Text
  , naBranch   :: Maybe Text
  , naMachine  :: Maybe Text
  } deriving stock (Eq, Show)

emptyNewArgs :: NewArgs
emptyNewArgs = NewArgs
  { naProvider = Nothing
  , naModel    = Nothing
  , naRepo     = Nothing
  , naBranch   = Nothing
  , naMachine  = Nothing
  }

parseNewArgs :: Text -> NewArgs
parseNewArgs raw =
  go (splitArgs raw) emptyNewArgs
  where
    go [] acc = acc
    go (flag : val : rest) acc
      | flag `elem` ["-p", "--provider"] = go rest acc { naProvider = Just val }
      | flag `elem` ["-m", "--model"]    = go rest acc { naModel    = Just val }
      | flag `elem` ["-r", "--repo"]     = go rest acc { naRepo     = Just val }
      | flag `elem` ["-b", "--branch"]   = go rest acc { naBranch   = Just val }
      | flag `elem` ["-x", "--machine"]  = go rest acc { naMachine  = Just val }
      | otherwise                        = go (val : rest) acc
    go (_flag : rest) acc = go rest acc

    splitArgs t = case T.words t of
      [] -> []
      ws -> ws

renderNewSessionConfirmation :: Text -> Text -> Text -> Text -> Text
renderNewSessionConfirmation newSid provider model oldSid =
  "new session " <> newSid
    <> " (" <> provider <> "/" <> model <> ")"
    <> " — prior session " <> oldSid
    <> " kept in /session list"
