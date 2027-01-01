{-# LANGUAGE OverloadedStrings #-}
-- | Shared atomic JSON persistence for small state files
-- (@\<state\>\/tabs.json@, @\<state\>\/cursors.json@).
--
-- The pattern — write @path.tmp@, chmod 0600, rename over the target, all
-- serialized by a module-level MVar so concurrent writes to the same file
-- cannot interleave — was duplicated across 'Seal.Tabs.Persist.saveTabList'
-- and is now needed by 'Seal.Channels.Cursor.Persist.saveCursorMap'. This
-- helper centralizes it so the two do not drift.
--
-- Note: 'Seal.Session.Store.saveSessionMeta' uses a different temp-file
-- strategy ('openBinaryTempFile' for a unique name per call) because it
-- guards against concurrent saves of the /same/ session file from multiple
-- threads without a shared lock; it is intentionally NOT consolidated here
-- (see the design doc's §6). This helper is for files where a single
-- module-level MVar is an acceptable serialization point.
module Seal.Util.AtomicJson
  ( saveJsonAtomic
  ) where

import Control.Concurrent.MVar (MVar, modifyMVar_, newMVar)
import Data.ByteString.Lazy qualified as BL
import System.Directory (createDirectoryIfMissing, renameFile)
import System.FilePath (takeDirectory)
import System.IO.Unsafe (unsafePerformIO)
import System.Posix.Files (setFileMode, unionFileModes, ownerReadMode, ownerWriteMode)

writeLock :: MVar ()
writeLock = unsafePerformIO (newMVar ())
{-# NOINLINE writeLock #-}

saveJsonAtomic :: FilePath -> BL.ByteString -> IO ()
saveJsonAtomic path bs = modifyMVar_ writeLock $ \_ -> do
  createDirectoryIfMissing True (takeDirectory path)
  let tmp = path <> ".tmp"
  BL.writeFile tmp bs
  setFileMode tmp (unionFileModes ownerReadMode ownerWriteMode)
  renameFile tmp path