{-# LANGUAGE OverloadedStrings #-}
-- | A session's own title: the name the session chose for itself.
--
-- Storage is a marker file, @\<sessionDir\>\/own-title@ — not a field of
-- @session.json@. That is deliberate, for the same reason 'Seal.Session.Mark'
-- keeps its word in a file: @session.json@ has many whole-record writers, any
-- of which could revert a field with a stale snapshot. A file only this module
-- writes cannot have that race — and, as a consequence, no write of this
-- feature can touch the person's @smDescription@ (the pencil's title): the two
-- titles live in different places and the person's always wins the cascade.
--
-- The read is tolerant by design. It runs once per session on the @lists@
-- path, so nothing about one odd file may throw; it refuses anything that is
-- not a regular file (no link is followed out of the session directory) and
-- reads at most 4096 bytes.
module Seal.Session.Title
  ( normalizeSessionTitle
  , sessionTitleMaxChars
  , readOwnTitle
  , writeOwnTitle
  , setOwnTitle
  , OwnTitleOutcome (..)
  ) where

import Control.Exception (IOException, try)
import Data.ByteString qualified as BS
import Data.Char (GeneralCategory (..), generalCategory, isAlphaNum, isControl, isSpace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory (createDirectoryIfMissing, renameFile)
import System.FilePath (takeBaseName, takeDirectory)
import System.IO (Handle, hClose, openBinaryTempFile)
import System.Posix.Files (getSymbolicLinkStatus, isRegularFile, setFileMode)
import System.Posix.IO
  ( OpenMode (..), OpenFileFlags (..), defaultFileFlags, fdToHandle, openFd )

import Seal.Config.Paths (SealPaths, sessionOwnTitlePath)
import Seal.Core.Types (SessionId, isValidSessionId, sessionIdText)
import Seal.Session.Meta (SessionMeta (..), readSessionMeta)

-- | The longest a normalized title may be, in characters, ellipsis included.
--
-- Requirements Constraint 4: the title is one short line that fits the rail.
sessionTitleMaxChars :: Int
sessionTitleMaxChars = 80

-- | The byte cap on the read. A title cannot be this big, so a bigger file is
-- not a title — and the cap is on the bytes read (not a size stat) because a
-- file can grow between the two.
ownTitleReadLimit :: Int
ownTitleReadLimit = 4096

-- | The outcome of a guarded write ('setOwnTitle').
data OwnTitleOutcome
  = OwnTitleSet Text
    -- ^ applied; the normalized title that was stored
  | OwnTitleRefused
    -- ^ the person has named the session — nothing was written
  | OwnTitleUnreadable
    -- ^ nothing readable was left (only whitespace, marks or controls)
  | OwnTitleNoSession
    -- ^ no @session.json@ for that id
  deriving stock (Eq, Show)

-- | Normalize a submitted title to what may be stored and shown.
--
-- In this order:
--
--   1. map every 'isSpace' character to one space — this is what makes
--      @\"fix the\\nbuild\"@ read @\"fix the build\"@: @Control@ is Cc and
--      includes @\\n@, @\\r@, @\\t@, so the whitespace pass must come /first/ or
--      the words would be joined. It also catches U+2028\/U+2029
--      (@LineSeparator@\/@ParagraphSeparator@ are 'isSpace'), which therefore
--      become spaces here;
--   2. drop the categories that mislead a reader — @Control@ (remaining C0\/C1,
--      ESC) and @Format@ (bidi overrides, zero-width space), plus 'isControl',
--      and (belt-and-braces, unreachable after step 1) @LineSeparator@\/
--      @ParagraphSeparator@. U+200C (ZWNJ) and U+200D (ZWJ) are kept: they are
--      part of real names (Persian, Indic) and compound emoji. This matters
--      beyond the rail — the title reaches a terminal through the CLI
--      @\/tab list@, where an ESC would be interpreted;
--   3. collapse every whitespace run to one space and trim both ends;
--   4. cut to 'sessionTitleMaxChars' (80) characters /in total, ellipsis
--      included/ — only when the text is over 80: take 79, drop trailing
--      whitespace again, append @…@. A title of 80 or fewer is returned
--      unchanged, which is what keeps normalization idempotent;
--   5. 'Nothing' if what is left is empty or contains no letter or number
--      ('isAlphaNum'). This runs /after/ the cut, so the result is a fixed
--      point: @\"!\"*79 ++ \"ok\"@ cuts to @\"!!…\"@, which has no letter or
--      number and is therefore 'Nothing' — checking first would return
--      @Just \"!!!…\"@, which re-normalizing refuses.
normalizeSessionTitle :: Text -> Maybe Text
normalizeSessionTitle raw
  | T.null cut || not (T.any isAlphaNum cut) = Nothing
  | otherwise = Just cut
  where
    spaced = T.map spaceOut raw
    kept   = T.filter keep spaced
    flat   = T.unwords (T.words kept)
    cut    = cutTitle flat

-- | Map a character that separates words to one space: every 'isSpace'
-- character, and (belt-and-braces — 'Data.Char.isSpace' is @False@ for them in
-- GHC) the Unicode line and paragraph separators U+2028/U+2029, which would
-- otherwise be dropped by 'keep' and join the words either side.
spaceOut :: Char -> Char
spaceOut c
  | isSpace c = ' '
  | otherwise = case generalCategory c of
      LineSeparator      -> ' '
      ParagraphSeparator -> ' '
      _                  -> c

-- | Whether a character may stay in a title. See 'normalizeSessionTitle'.
keep :: Char -> Bool
keep c
  | c == '\x200C' || c == '\x200D' = True   -- ZWNJ, ZWJ
  | otherwise = case generalCategory c of
      Control            -> False
      Format             -> False
      LineSeparator      -> False
      ParagraphSeparator -> False
      _                  -> not (isControl c)

-- | Cut a flat title to 'sessionTitleMaxChars', ellipsis included. Only a
-- title that is over the bound is cut and ellipsized.
cutTitle :: Text -> Text
cutTitle t
  | T.length t <= sessionTitleMaxChars = t
  | otherwise = T.dropWhileEnd (== ' ') (T.take (sessionTitleMaxChars - 1) t) <> "…"

-- | Read a session's own title.
--
-- 'Nothing' for an invalid id (never asserts — see 'sessionOwnTitlePath', the
-- write path's builder), an absent file, anything that is not a regular file
-- (@lstat@ then an @O_NOFOLLOW@ open, so a planted symlink cannot pull another
-- @~\/.seal@ file into the rail, the chat header or the CLI terminal), an
-- unreadable file, a file over the 4 KiB cap, a blank one, or one with no
-- readable characters.
--
-- Nothing here can throw: the id check is a total pure predicate, the open and
-- read are wrapped in 'try', and the decode is lenient (a strict decode throws
-- 'UnicodeException', which is not an 'IOException').
readOwnTitle :: SealPaths -> SessionId -> IO (Maybe Text)
readOwnTitle paths sid
  | not (isValidSessionId (sessionIdText sid)) = pure Nothing
  | otherwise = do
      let path = sessionOwnTitlePath paths sid
      eRes <- try @IOException (readRegular path)
      pure $ case eRes of
        Left _ -> Nothing
        Right Nothing -> Nothing
        Right (Just raw) -> case TE.decodeUtf8' raw of
          Left _   -> Nothing   -- invalid UTF-8 is not a title
          Right t  -> normalizeSessionTitle t

-- | Read at most 'ownTitleReadLimit' bytes of a path known to be present.
-- A full buffer plus one means the file is over the cap, which is not a title.
readRegular :: FilePath -> IO (Maybe BS.ByteString)
readRegular path = do
  st <- getSymbolicLinkStatus path
  if not (isRegularFile st)
    then pure Nothing
    else do
      -- O_NOFOLLOW: the regular-file predicate is atomic with the open. The
      -- lstat above has already refused a FIFO or a directory, so this open
      -- cannot block on one. nonBlock is belt-and-braces.
      fd <- openFd path ReadOnly defaultFileFlags { nofollow = True, nonBlock = True }
      h <- fdToHandle fd
      eBs <- try @IOException (readCapped h)
      hClose h
      pure $ case eBs of
        Left _  -> Nothing
        Right bs
          | BS.length bs > ownTitleReadLimit -> Nothing
          | otherwise                        -> Just bs

readCapped :: Handle -> IO BS.ByteString
readCapped h = BS.hGet h (ownTitleReadLimit + 1)

-- | Write a session's own title, atomically.
--
-- A unique temp file in the session directory, chmod @0600@, then rename — the
-- shape of 'Seal.Session.Mark.writeSessionMark'. A half-written title file
-- must never exist, because a truncated title would surface as a partial name.
--
-- There is no delete path: nothing in this feature removes a session's title.
-- Only the person takes a title away, by naming the session themselves.
writeOwnTitle :: SealPaths -> SessionId -> Text -> IO ()
writeOwnTitle paths sid title = do
  let path = sessionOwnTitlePath paths sid
      dir  = takeDirectory path
  createDirectoryIfMissing True dir
  setFileMode dir 0o700
  (tmp, h) <- openBinaryTempFile dir (takeBaseName path <> ".tmp")
  BS.hPut h (TE.encodeUtf8 title)
  hClose h
  setFileMode tmp 0o600
  renameFile tmp path

-- | The guarded write: set a session's own title, unless the person has
-- already named the session.
--
-- 1. read the session's meta; 'Nothing' → 'OwnTitleNoSession';
-- 2. a non-blank @smDescription@ → 'OwnTitleRefused' (a blank one counts as
--    /not named/, the same tolerance 'updateSessionDescription' applies);
-- 3. normalize → 'Nothing' → 'OwnTitleUnreadable'; @Just t@ → write, then
--    'OwnTitleSet' t.
--
-- There is no post-write re-check and no delete: the write is temp+rename, so
-- \"the file it just wrote\" is indistinguishable from a previous good title,
-- and the display prefers the person's @description@ over the session's title
-- in every reader that shows the session's name — so a title that slips past
-- the guard is invisible anyway.
setOwnTitle :: SealPaths -> SessionId -> Text -> IO OwnTitleOutcome
setOwnTitle paths sid title = do
  mMeta <- readSessionMeta paths sid
  case mMeta of
    Nothing -> pure OwnTitleNoSession
    Just meta
      | personNamed (smDescription meta) -> pure OwnTitleRefused
      | otherwise -> case normalizeSessionTitle title of
          Nothing -> pure OwnTitleUnreadable
          Just t  -> do
            writeOwnTitle paths sid t
            pure (OwnTitleSet t)

-- | Whether the person has named the session. A blank or whitespace-only
-- title counts as not named.
personNamed :: Maybe Text -> Bool
personNamed mDesc = case mDesc of
  Just d  -> not (T.null (T.strip d))
  Nothing -> False
