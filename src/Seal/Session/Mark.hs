{-# LANGUAGE OverloadedStrings #-}
-- | The session /mark/: what a person has decided about a session's fate
-- (@On hold@, @Done@, @Abandoned@), or @active@ for one still in play.
--
-- Storage is a marker file, @\<sessionDir\>\/mark@, beside @archived@ — not a
-- field of @session.json@. That is deliberate: @session.json@ has a dozen
-- whole-record writers across six threads, any of which could revert a field
-- with a stale snapshot. A file only this module writes cannot have that race.
--
-- 'MarkActive' means /no file/. A session that was never marked carries no
-- extra file, and clearing a mark removes it — exactly how @archived@ works.
-- The other three store the word itself, so a human reading the directory can
-- see it, and a future mark needs no new filename.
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

-- | A session's mark. 'MarkActive' is the default and the absence of a file.
data SessionMark = MarkActive | MarkOnHold | MarkDone | MarkAbandoned
  deriving stock (Eq, Ord, Show, Enum, Bounded)

-- | The stored word, and the wire value. One vocabulary for both, so a bug
-- cannot make the file and the JSON disagree.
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

-- | Whether a session with this mark may hold a tab. Only @active@ may: the
-- mark's whole point is that choosing one closes the tab and frees the slot.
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
    -- Tolerant of a concurrent clear: two clears racing would otherwise make
    -- the second removeFile throw ENOENT. "Already unmarked" is the state the
    -- caller asked for, so it is success.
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
