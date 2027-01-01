{-# LANGUAGE OverloadedStrings #-}
module Seal.Session.Mark
  ( SessionMark (..)
  , markWire
  , parseMark
  , markAllowsTab
  , readSessionMark
  , writeSessionMark
  ) where

import Control.Exception (IOException, try)
import Data.ByteString qualified as BS
import Data.Either (fromRight)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import System.Directory
  ( createDirectoryIfMissing, doesFileExist, removeFile, renameFile )
import System.FilePath (takeBaseName, takeDirectory)
import System.IO (hClose, openBinaryTempFile)
import System.Posix.Files (setFileMode)

import Seal.Config.Paths (SealPaths, sessionMarkPath)
import Seal.Core.Types (SessionId)

data SessionMark = MarkActive | MarkOnHold | MarkDone | MarkAbandoned
  deriving stock (Eq, Ord, Show, Enum, Bounded)

markWire :: SessionMark -> Text
markWire = \case
  MarkActive    -> "active"
  MarkOnHold    -> "on_hold"
  MarkDone      -> "done"
  MarkAbandoned -> "abandoned"

-- | Parse a stored or submitted word. Closed set: anything else is 'Left'.
--
-- The route uses this, so a typo in a request is a @400@ rather than a silent
-- @active@. (The /reader/ is tolerant — see 'readSessionMark' — because a
-- directory must never fail to list over one odd file.)
parseMark :: Text -> Either Text SessionMark
parseMark raw = case raw of
  "active"    -> Right MarkActive
  "on_hold"   -> Right MarkOnHold
  "done"      -> Right MarkDone
  "abandoned" -> Right MarkAbandoned
  other       -> Left ("unknown session mark: " <> other)

markAllowsTab :: SessionMark -> Bool
markAllowsTab = \case
  MarkActive -> True
  _          -> False

-- | Read a session's mark. An absent file, an unreadable one, or a word
-- outside the closed set all read as 'MarkActive': "unmarked" is the safe
-- reading, and the operator can always re-mark. A newer Seal's fifth mark
-- must not hide the session from an older one.
--
-- The decode is lenient on purpose. A mark file is one odd file in a session
-- directory, and this reader runs once per session on the @lists@ path: a
-- single stray non-UTF-8 byte must not throw and take the whole snapshot
-- down with it. (A strict 'TE.decodeUtf8' throws 'UnicodeException', which
-- is not an 'IOException', so the 'try' beside it could not catch it.)
readSessionMark :: SealPaths -> SessionId -> IO SessionMark
readSessionMark paths sid = do
  let path = sessionMarkPath paths sid
  exists <- doesFileExist path
  if not exists
    then pure MarkActive
    else do
      bytes <- try @IOException (BS.readFile path)
      pure $ case bytes of
        Left _ -> MarkActive
        Right raw ->
          fromRight MarkActive (parseMark (T.strip (TE.decodeUtf8With lenientDecode raw)))

-- | Write a session's mark, or clear it for 'MarkActive'.
--
-- Atomic: a unique temp file in the session dir, chmod @0600@, then rename.
-- A half-written mark file must never exist, because a truncated word would
-- read as @active@ and silently unmark the session.
writeSessionMark :: SealPaths -> SessionId -> SessionMark -> IO ()
writeSessionMark paths sid mark = case mark of
  MarkActive -> do
    let path = sessionMarkPath paths sid
    _ <- try @IOException (removeFile path) :: IO (Either IOException ())
    pure ()
  _ -> do
    let path = sessionMarkPath paths sid
        dir  = takeDirectory path
    createDirectoryIfMissing True dir
    setFileMode dir 0o700
    (tmp, h) <- openBinaryTempFile dir (takeBaseName path <> ".tmp")
    BS.hPut h (TE.encodeUtf8 (markWire mark))
    hClose h
    setFileMode tmp 0o600
    renameFile tmp path
