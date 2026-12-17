{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | Append-only session transcript with a single-writer daemon.
--
-- Two coexisting on-disk formats:
--
-- [Legacy] @transcript.jsonl@ — one 'TranscriptEntry' per line, the old O(N²)
-- format where each 'Request' entry re-serializes the whole prior
-- conversation. Read-only for new sessions; old sessions are still readable.
--
-- [New] @conversation.jsonl@ + @entries.jsonl@ + @conversation.idx@ — the
-- indexed transcript format. @conversation.jsonl@ is one raw 'Message' per
-- line (the pure content list, grown by deltas). @entries.jsonl@ is one 'EntryRecord' per event
-- (payload-free, with an envelope-delta recorded only when changed). The new
-- format is what the writer produces for sessions that did not already have a
-- @transcript.jsonl@.
--
-- 'recordAndAck' returns ONLY after the entry is fsync'd to disk — the
-- durability primitive the Untrusted dispatch gate depends on
-- (ACK-before-execute).
--
-- Integrity rests on the append-only single-writer + fsync, and on keeping
-- untrusted actions off the box that holds the log — not on a hash chain.
module Seal.Handles.Transcript
  ( TranscriptHandle (..)
  , withTranscript
  , fakeTranscript
  , withIndexedTranscript
  , fakeIndexedTranscript
  , IndexedTranscriptHandle (..)
  , IndexedTranscriptWrite (..)
  , TranscriptError (..)
  , TranscriptDiagnostics (..)
  , emptyTranscriptDiagnostics
  , completionHarnessTag
  , pendingCompletionCount
  , defaultAckTimeoutUs

  , appendCompletionToSidecar
  , readAndClearCompletions
  , readEntries
  , redactMessages
  , redactToolInput
  , redactSecretInput
  , collectSecretValues
  , scrubTextValues
  , redactedSecretPlaceholder
  ) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar
import Control.Concurrent.STM
  ( TMVar, atomically, newEmptyTMVarIO, newTQueueIO, newTVarIO
  , modifyTVar', orElse, putTMVar, readTQueue, readTVar, readTVarIO, retry
  , takeTMVar, tryPutTMVar, tryReadTQueue, writeTQueue, writeTVar )
import Control.Exception (bracket, catch, IOException, SomeException, throwIO)
import Control.Monad (void, foldM, unless, when)
import Data.Aeson (Value (..), decode)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe qualified as BSU
import Data.IORef (IORef, modifyIORef', newIORef, readIORef)
import Data.List (mapAccumL, sortOn)
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Ord (Down (..))
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word8)
import Foreign.Ptr (Ptr, castPtr, plusPtr)
import System.Directory (doesFileExist, renameFile, removeFile)
import System.FilePath ((</>))
import System.Posix.IO
  ( OpenFileFlags (..), OpenMode (..), closeFd, defaultFileFlags
  , fdWriteBuf, fdSeek, openFd )
import System.Posix.Types (Fd, FileMode)
import System.Posix.Unistd (fileSynchronise)
import System.IO (SeekMode(..))

import Katip (Severity (..), ls)
import Seal.Config.Paths (SealPaths, sessionDir)
import Seal.Core.Types (OpName (..), ToolCallId, ModelId (..), SessionId)
import Seal.ISA.Registry (secretOpcodes)
import Seal.Logging.Global (globalLogIO)
import Seal.Providers.Class
  ( ContentBlock (..), Message (msgContent), pattern Message, Role (..)
  , ToolResultPart (..), ToolChoice (..) )
import Seal.Session.Log (appendSessionLog)
import Seal.Transcript.Conv (ConvLine (..), encodeConvLine, readConversation)
import Seal.Transcript.ConvIndex (buildIndex, writeIdxEntry)
import Seal.Transcript.Entries
  ( EntryKind (..), EntryRecord (..), Envelope (..), EnvelopeDelta (..)
  , emptyEnvelopeDelta, applyDelta, encodeEntryRecordRaw )
import Seal.Transcript.Error (TranscriptError (..))
import Seal.Transcript.Types
  ( TranscriptEntry (..), encodeEntryRaw )

-- | The @erHarness@ tag the turn engine stamps on the entry that injects a
-- completed sub-agent's message into the conversation. The writer uses it to
-- recognise a completion injection and to assert that the injected messages
-- actually reach the reader that builds the model's context.
completionHarnessTag :: Text
completionHarnessTag = "subagent-completion"

-- | Handle to the legacy single-file transcript writer. All fields are
-- functions so the type is uniform between the real (file-backed) and fake
-- (in-memory) variants.
data TranscriptHandle = TranscriptHandle
  { recordAndAck :: TranscriptEntry -> IO ()
  -- ^ Enqueue an entry and block until it is flushed and fsync'd to disk.
  , recordAsync :: TranscriptEntry -> IO ()
  -- ^ Fire-and-forget enqueue; no durability guarantee before return.
  , closeTranscript :: IO ()
  -- ^ No-op for the file-backed handle (bracket closes the fd); available
  -- for callers that want an explicit close point.
  }

-- | A unit of work for the single-writer daemon. 'Write' carries an entry and
-- an optional ack slot (filled after fsync). 'Shutdown' tells the daemon to
-- drain any remaining queued writes, fill its ack slot, and exit.
data Item
  = Write TranscriptEntry (Maybe (TMVar ()))
  | Shutdown (TMVar ())

-- | Write the strict 'ByteString' to 'fd' using the Posix primitive, which
-- bypasses any user-space buffer. Loops until the whole buffer is written,
-- advancing past each (possibly short) write; 'fdWriteBuf' itself retries the
-- underlying syscall on @EINTR@, so an interrupted write resumes rather than
-- truncating the line.
writeFd :: Fd -> BS.ByteString -> IO ()
writeFd fd bs =
  BSU.unsafeUseAsCStringLen bs $ \(ptr, len) ->
    go (castPtr ptr) len
  where
    go :: Ptr Word8 -> Int -> IO ()
    go _ 0 = pure ()
    go ptr remaining = do
      written <- fromIntegral <$> fdWriteBuf fd ptr (fromIntegral remaining)
      go (ptr `plusPtr` written) (remaining - written)

-- | Open the transcript file in O_APPEND mode, spawn the single-writer daemon,
-- run @action@, then close. Every 'recordAndAck' blocks until 'fileSynchronise'
-- returns, guaranteeing the entry is durable before the caller proceeds.
withTranscript :: FilePath -> (TranscriptHandle -> IO a) -> IO a
withTranscript path action = do
  q <- newTQueueIO
  let flags = defaultFileFlags
        { append = True
        , creat = Just (0o600 :: FileMode)
        }
      ack = maybe (pure ()) (\tv -> atomically (putTMVar tv ()))
      writeEntry fd e = do
        writeFd fd (encodeEntryRaw e <> "\n")
        fileSynchronise fd
      -- Drain every currently-queued write (used at shutdown), fsyncing and
      -- acking each, so nothing is lost before the fd is closed.
      drain fd = do
        next <- atomically (tryReadTQueue q)
        case next of
          Nothing -> pure ()
          Just (Write e mack) -> writeEntry fd e >> ack mack >> drain fd
          Just (Shutdown done) -> atomically (putTMVar done ()) >> drain fd
      -- Single-writer daemon: process writes; on Shutdown, drain the queue,
      -- signal completion, and exit (no 'forever', so it stops deterministically).
      daemon fd = do
        item <- atomically (readTQueue q)
        case item of
          Write e mack -> writeEntry fd e >> ack mack >> daemon fd
          Shutdown done -> drain fd >> atomically (putTMVar done ())
      -- Cleanup: tell the daemon to drain+exit and WAIT for it before closing
      -- the fd, so no queued write races (or writes to) a closed fd.
      shutdown fd = do
        done <- newEmptyTMVarIO
        atomically (writeTQueue q (Shutdown done))
        atomically (takeTMVar done)
        closeFd fd
  bracket (openFd path WriteOnly flags) shutdown $ \fd -> do
    void $ forkIO (daemon fd)
    let enqueue e = atomically (writeTQueue q (Write e Nothing))
        ackWrite e = do
          tv <- newEmptyTMVarIO
          atomically (writeTQueue q (Write e (Just tv)))
          atomically (takeTMVar tv)
    action TranscriptHandle
      { recordAndAck = ackWrite
      , recordAsync = enqueue
      , closeTranscript = pure ()
      }

-- | In-memory handle for tests. Records entries in invocation order. No file
-- IO, no daemon thread. The second element of the pair reads back the log.
fakeTranscript :: IO (TranscriptHandle, IO [TranscriptEntry])
fakeTranscript = do
  ref <- newMVar ([] :: [TranscriptEntry])
  let push e = modifyMVar_ ref (pure . (++ [e]))
  pure
    ( TranscriptHandle
        { recordAndAck = push
        , recordAsync = push
        , closeTranscript = pure ()
        }
    , readMVar ref
    )

-- ---------------------------------------------------------------------------
-- Indexed transcript format (conversation.jsonl + entries.jsonl)
-- ---------------------------------------------------------------------------

-- | A structured write request for the indexed transcript writer. The writer diffs
-- @itwMessages@ against the conversation as it exists on disk and appends only
-- the new lines (with @CbToolResult@ parts redacted), then appends the entry
-- record. Crash semantics: messages first, then the entry line, so a torn tail
-- leaves at most orphan message lines / a malformed last line — both already
-- tolerated by the skip-malformed decode path.
data IndexedTranscriptWrite = IndexedTranscriptWrite
  { itwMessages :: [Message]
  -- ^ The full message list in effect at this turn (the conversation prefix +
  -- any new messages). The writer diffs against the on-disk conversation and
  -- appends only the new lines.
  , itwEntry    :: EntryRecord
  -- ^ The event line to append to @entries.jsonl@.
  }

-- | Handle to the indexed transcript writer. 'itwRecordAndAck' blocks until both files
-- are fsync'd; 'itwRecordAsync' is fire-and-forget.
data IndexedTranscriptHandle = IndexedTranscriptHandle
  { itwRecordAndAck :: IndexedTranscriptWrite -> IO ()
  , itwRecordAsync  :: IndexedTranscriptWrite -> IO ()
  , itwReadConversation :: IO [Message]
  -- ^ Read back the on-disk conversation (for tests / replay).
  , itwReadEntries     :: IO [EntryRecord]
  -- ^ Read back the on-disk entry log.
  , itwSetSecretOps    :: Set OpName -> IO ()
  -- ^ Set the set of opcode names whose tool results should be redacted from
  -- the on-disk conversation file. Call this after building the ISA registry
  -- so the writer knows which 'CbToolResult's may carry secrets. Results from
  -- opcodes NOT in this set (e.g. SHELL_EXEC, FILE_READ) pass through verbatim.
  , itwCloseTranscript :: IO ()
  , itwIsAlive :: IO Bool
  -- ^ Is the single-writer daemon still running? Returns 'False' after a
  -- write error killed it. Callers that depend on durability (the dispatch
  -- ACK-before-execute gate) should check this before trusting a prior write.
  , itwDiagnostics :: IO TranscriptDiagnostics
  -- ^ Counters for the writer's internal invariants. Both counters are
  -- expected to stay at zero: a non-zero value means the transcript and
  -- the conversation handed to the model have diverged (see
  -- @docs\/plans\/2026-10-22-subagent-completion-delivery-diagnosis.md@).
  , itwRecordedLength :: IO Int
  -- ^ How many conversation messages the writer has recorded so far. The
  -- writer's own view of the conversation — compare against
  -- @length <$> itwReadConversation@ to spot a reader that is behind the
  -- writer (a completion injection the model never saw).
  , itwLastFailure :: IO (Maybe SomeException)
  -- ^ The exception that killed the daemon, if it died. 'Nothing' for a
  -- healthy writer (or a fake).
  --
  -- Without this the caller only ever learns that the transcript became
  -- unavailable, which says nothing about /why/. In the incident that
  -- motivated this field, the daemon died of a strict UTF-8 decode while the
  -- caller saw only "the writer died" — so the report said the useless thing
  -- instead of the actionable one. 'Seal.Transcript.TurnFailure.classify'
  -- unwraps this to name the real cause.
  }

-- | Invariant counters for the indexed transcript writer.
--
-- Both counters describe ways the transcript can drift away from the
-- conversation the model is actually given:
--
-- * 'tdInjectedTailMisses' — a read that did not contain a completion
--   injection the writer had already been asked to record. The model is
--   then told that a sub-agent is still running while its verdict sits in
--   the transcript.
-- * 'tdDesyncEvents' — a write whose incoming conversation was not a
--   prefix-extension of the conversation the writer had recorded. The
--   writer's positional diff then slices the wrong range and silently
--   drops messages from @conversation.jsonl@.
data TranscriptDiagnostics = TranscriptDiagnostics
  { tdInjectedTailMisses :: Int
  -- ^ Reads that missed a pending completion injection.
  , tdDesyncEvents :: Int
  -- ^ Writes whose incoming conversation diverged from the writer's.
  , tdDesyncDroppedMessages :: Int
  -- ^ Total messages the writer had to drop because of a desync.
  }
  deriving stock (Eq, Show)

-- | A diagnostics record with every counter at zero.
emptyTranscriptDiagnostics :: TranscriptDiagnostics
emptyTranscriptDiagnostics = TranscriptDiagnostics
  { tdInjectedTailMisses = 0
  , tdDesyncEvents = 0
  , tdDesyncDroppedMessages = 0
  }

-- | Default ACK timeout (30 seconds). If the daemon does not acknowledge a
-- write within this window, 'itwRecordAndAck' raises 'TranscriptError' instead
-- of hanging forever. Tuned generously — normal writes complete in
-- milliseconds; 30s is a fail-safe for a stuck/dead daemon, not a performance
-- bound.
defaultAckTimeoutUs :: Int
defaultAckTimeoutUs = 30_000_000

-- | The daemon's accumulated state: the conversation lines written so far (so
-- the diff can be computed without re-reading the file each turn) and the
-- fsync'd fds.
data IndexedTranscriptState = IndexedTranscriptState
  { itsConvFd :: Fd
  , itsEntriesFd :: Fd
  , itsConvIdxFd :: Fd
  -- ^ The fd for @conversation.idx@ (O_APPEND). Appended after each
  -- conversation line is written + fsync'd.
  , itsWritten :: [Message]
  -- ^ The conversation as it exists on disk, in order. Grown by each write
  -- so the next diff can be computed in-memory.
  , itsSecretOpsRef :: IORef (Set OpName)
  -- ^ The set of opcode names whose tool results may carry secrets and must
  -- be redacted from the on-disk conversation file. An IORef so the caller
  -- can set it after building the registry (the registry construction may
  -- depend on values only available inside the 'withIndexedTranscript'
  -- callback, e.g. session id or worker functions).
  , itsPriorEnv :: Maybe Envelope
  -- ^ The effective envelope at the most recent 'EKRequest' entry. Used by
  -- 'writeOne' to compute a minimal 'EnvelopeDelta' — only fields that
  -- differ from the prior envelope are emitted, so a stable system prompt
  -- + tools array isn't re-serialized on every turn (a 146-turn session
  -- with a 36KB system prompt would otherwise waste ~5MB). 'Nothing' until
  -- the first request entry lands.
  }

-- | A work item for the indexed transcript daemon.
data IndexedTranscriptItem
  = ITWrite IndexedTranscriptWrite (Maybe (TMVar ()))
  | ITShutdown (TMVar ())

-- | Open both files in O_APPEND mode, spawn the single-writer daemon, run
-- @action@, then close. Every 'itwRecordAndAck' blocks until both files are
-- fsync'd.
--
-- If the session directory already contains a legacy @transcript.jsonl@ and no
-- @conversation.jsonl@, the legacy file is left untouched (the legacy read path
-- handles it); the new writer simply creates the two new files alongside it.
withIndexedTranscript :: FilePath -> (IndexedTranscriptHandle -> IO a) -> IO a
withIndexedTranscript dir action = do
  q <- newTQueueIO
  aliveRef <- newTVarIO True
  diagTv <- newTVarIO emptyTranscriptDiagnostics
  writtenLenTv <- newTVarIO 0
  pendingInjectedTv <- newTVarIO []
  let sessionLog = dir </> "seal.log"
  let convPath     = dir </> "conversation.jsonl"
      entriesPath  = dir </> "entries.jsonl"
      idxPath      = dir </> "conversation.idx"
      flags = defaultFileFlags
        { append = True
        , creat = Just (0o600 :: FileMode)
        }
      ack = maybe (pure ()) (\tv -> atomically (putTMVar tv ()))
      writeOne st (IndexedTranscriptWrite msgs entry) = do
        secretOps <- readIORef (itsSecretOpsRef st)
        let redactedMsgs = redactMessages secretOps msgs msgs
            writtenLen = length (itsWritten st)
            -- Positional suffix extraction: the entry's erConvLen tells us
            -- the total conversation length after this write (for
            -- request/response) or the number of new lines (for harness).
            -- For request/response: new = take (erConvLen - writtenLen)
            --   (drop writtenLen redactedMsgs)
            -- For harness: erConvLen is a delta, so new = take erConvLen
            --   (drop writtenLen redactedMsgs)
            -- For compaction: erConvLen is the new cursor (total), same as
            --   request/response.
            newLen = case erKind entry of
              EKHarness -> erConvLen entry
              _ -> max 0 (erConvLen entry - writtenLen)
            new = take newLen (drop writtenLen redactedMsgs)
        checkAlignment st redactedMsgs entry
        -- 1. Append new conversation lines + index entries, fsync both.
        convOffset <- fromIntegral <$> fdSeek (itsConvFd st) SeekFromEnd 0
        newOffset <- foldM (\off m -> do
            let bs = encodeConvLine (ConvLine m) <> "\n"
            writeFd (itsConvFd st) bs
            let off' = off + fromIntegral (BS.length bs)
            writeIdxEntry (itsConvIdxFd st) off'
            pure off'
          ) convOffset new
        _ <- newOffset `seq` pure ()
        fileSynchronise (itsConvFd st)
        fileSynchronise (itsConvIdxFd st)
        -- 2. Compute a minimal envelope delta for EKRequest entries. The
        -- caller passes a FULL delta (every field set to 'Just'); the writer
        -- compares it against the prior effective envelope and emits only
        -- the fields that differ. This keeps a stable system prompt + tools
        -- array from being re-serialized on every turn (a 146-turn session
        -- with a 36KB system prompt would otherwise waste ~5MB). The first
        -- request (no prior envelope) emits the full delta so
        -- reconstruction has a baseline to fold from.
        let (entry', mNextEnv) = case erKind entry of
              EKRequest -> case erEnvelope entry of
                Just delta ->
                  let baseline = fromMaybe defaultEnv (itsPriorEnv st)
                      nextEnv = applyDelta baseline delta
                      minimal = minimalDelta (itsPriorEnv st) nextEnv
                  in (entry { erEnvelope = minimal }, Just nextEnv)
                Nothing -> (entry, itsPriorEnv st)
              _ -> (entry, itsPriorEnv st)
        -- 3. Append the entry line, fsync. The entry's own @input@ is
        -- redacted here rather than at each producer: this is the sole
        -- encoder of entry records, so no future site can miss it.
        writeFd (itsEntriesFd st) (encodeEntryRecordRaw (redactEntryMeta secretOps entry') <> "\n")
        fileSynchronise (itsEntriesFd st)
        let st' = st { itsWritten = itsWritten st <> new, itsPriorEnv = mNextEnv }
        atomically (writeTVar writtenLenTv (length (itsWritten st')))
        -- The injection is on disk now: a later read that still misses it is
        -- a torn read, not a race with the writer.
        when (erHarness entry == Just completionHarnessTag) $
          atomically (writeTVar pendingInjectedTv [])
        pure st'
      -- | Assert that the caller's conversation is a prefix-extension of
      -- the conversation the writer has recorded. When it is not, the
      -- positional diff below slices the wrong range and silently drops
      -- messages from @conversation.jsonl@ — the transcript then no longer
      -- matches the conversation the model was given.
      --
      -- Two cheap checks, no full prefix scan:
      --
      -- * a non-harness entry whose @erConvLen@ is below the writer's
      --   length means the caller's list is SHORTER than what the writer
      --   has recorded, so the writer will drop @writtenLen - erConvLen@
      --   messages;
      -- * a non-harness entry whose last already-written message differs
      --   from the caller's message at the same position means the two
      --   conversations have drifted apart (same length, different
      --   content) — the file and the model's context disagree.
      checkAlignment st redactedMsgs entry = do
        let writtenLen = length (itsWritten st)
            isHarness = erKind entry == EKHarness
            -- A write that carries no conversation messages (the
            -- ACK-before-execute entries, the session preamble) appends
            -- nothing to @conversation.jsonl@ and cannot desync it.
            carriesMessages = not (null redactedMsgs)
            -- Two conversations are "the same conversation" when they
            -- start with the same message. A caller that writes a
            -- DIFFERENT conversation (the @\/model@ and @\/stop@
            -- notices, which append one message to a session whose
            -- conversation they did not read) is not desyncing anything
            -- — its write is a no-op against the writer's state, which is
            -- a separate (pre-existing) issue.
            sameConversation =
              carriesMessages
              && not (null (itsWritten st))
              && elementAt 0 redactedMsgs == elementAt 0 (itsWritten st)
            -- The caller's conversation length: its own claim, capped by
            -- the number of messages it actually handed over.
            callerLen = min (erConvLen entry) (length redactedMsgs)
            tooShort =
              not isHarness
              && carriesMessages
              && sameConversation
              && callerLen < writtenLen
            tailMismatch =
              not isHarness
              && carriesMessages
              && writtenLen > 0
              && case (lastOf (itsWritten st), elementAt (writtenLen - 1) redactedMsgs) of
                   (Just a, Just b) -> a /= b
                   _                -> False
        when (tooShort || tailMismatch) $ do
          let dropped = max 0 (writtenLen - callerLen)
          atomically (modifyTVar' diagTv $ \d -> d
            { tdDesyncEvents = tdDesyncEvents d + 1
            , tdDesyncDroppedMessages = tdDesyncDroppedMessages d + dropped
            })
          globalLogIO ErrorS
            (ls ("[transcript-diag] DESYNC: the caller's conversation is not a "
              <> "prefix-extension of the writer's. writerLen=" <> T.pack (show writtenLen)
              <> " callerLen=" <> T.pack (show callerLen)
              <> " dropped=" <> T.pack (show dropped)
              <> " tailMismatch=" <> (if tailMismatch then "true" else "false")))
          appendSessionLog (Just sessionLog) "ERROR"
            ("[transcript-diag] DESYNC: caller conversation is not a "
              <> "prefix-extension of the writer's conversation. writerLen="
              <> T.pack (show writtenLen) <> " callerLen=" <> T.pack (show callerLen)
              <> " droppedMessages=" <> T.pack (show dropped))
      drain st = do
        next <- atomically (tryReadTQueue q)
        case next of
          Nothing -> pure st
          Just (ITWrite w mack) -> do
            st' <- writeOne st w
            ack mack
            drain st'
          Just (ITShutdown done) -> do
            atomically (putTMVar done ())
            drain st
      daemon st = do
        item <- atomically (readTQueue q)
        case item of
          ITWrite w mack -> do
            st' <- writeOne st w
            ack mack
            daemon st'
          ITShutdown done -> do
            st' <- drain st
            atomically (putTMVar done ())
            pure st'
      shutdown convFd entriesFd idxFd done = do
        atomically (writeTQueue q (ITShutdown done))
        -- Wait for the daemon to acknowledge the shutdown, but NEVER
        -- unconditionally: if the writer died mid-turn, nothing remains to
        -- consume the 'ITShutdown' we just queued, and a plain 'takeTMVar'
        -- then blocks the bracket forever. That hang is not cosmetic — it
        -- strands the turn thread ("thread blocked indefinitely in an STM
        -- transaction") and skips the 'closeFd' calls below, leaking three
        -- descriptors per failed turn (a crashed session leaked four handle
        -- sets, one per dead turn). A dead-daemon shutdown takes the
        -- 'aliveRef' branch instead and closes the fds unconditionally.
        _ <- atomically $
          (Just <$> takeTMVar done)
            `orElse` (do
               stillAlive <- readTVar aliveRef
               if stillAlive then retry else pure Nothing)
        closeFd convFd
        closeFd entriesFd
        closeFd idxFd
  -- Read existing conversation (if any) so the diff starts from the right
  -- baseline. A torn legacy file or a fresh session yields [].
  existingConv <- do
    exists <- doesFileExist convPath
    if exists
      then readConversation <$> BS.readFile convPath
      else pure []
  -- Build the index if missing (one-time migration for pre-existing sessions).
  -- For fresh sessions, write the initial [0] offset so the index is valid
  -- (not empty) before the daemon's first write.
  convExists <- doesFileExist convPath
  idxExists  <- doesFileExist idxPath
  if convExists && not idxExists
    then void (buildIndex convPath idxPath)
    else when (not convExists && not idxExists) $ do
      -- Create the index with the initial [0] offset
      let idxFlags = defaultFileFlags { append = False, creat = Just (0o600 :: FileMode) }
      idxFd0 <- openFd idxPath WriteOnly idxFlags
      writeIdxEntry idxFd0 0
      fileSynchronise idxFd0
      closeFd idxFd0
  bracket
    (do convFd     <- openFd convPath    WriteOnly flags
        entriesFd  <- openFd entriesPath WriteOnly flags
        idxFd      <- openFd idxPath     WriteOnly flags
        pure (convFd, entriesFd, idxFd))
    (\(convFd, entriesFd, idxFd) -> do
        done <- newEmptyTMVarIO
        shutdown convFd entriesFd idxFd done)
    $ \(convFd, entriesFd, idxFd) -> do
        -- Seeded, not empty: an unwired handle must still redact the
        -- opcodes the codebase knows to be secret. The child worker never
        -- called 'itwSetSecretOps', so an empty default made redaction a
        -- no-op for every sub-agent -- a vault plaintext reached disk in
        -- both directions. A default that is safe without being wired means
        -- the failure mode of forgetting is over-redaction, not a leak.
        -- 'itwSetSecretOps' only ever widens it.
        secretOpsRef <- newIORef secretOpcodes
        -- Set by the daemon's handler BEFORE it flips aliveRef, so any caller
        -- that observes the death also sees the cause (no torn read).
        lastFailureTv <- newTVarIO Nothing
        let st0 = IndexedTranscriptState convFd entriesFd idxFd existingConv secretOpsRef Nothing
            -- The daemon with an exception handler: if writeOne throws, mark
            -- the daemon dead, fail every queued ACK (so callers blocked on
            -- takeTMVar unblock immediately), and log to stderr. The daemon
            -- then exits — no further writes are attempted.
            safeDaemon st =
              daemon st `catch` \e -> do
                -- Order matters: record the cause, THEN mark dead. A caller
                -- that sees aliveRef=False is guaranteed to find the cause.
                atomically (writeTVar lastFailureTv (Just e))
                atomically (writeTVar aliveRef False)
                globalLogIO ErrorS ("[transcript] writer daemon died: " <> ls (T.pack (show (e :: SomeException))))
                -- Drain remaining queue items WITHOUT filling their ACK slots
                -- (the writes never completed). Callers blocked on takeTMVar
                -- unblock via the aliveRef check in ackWrite's orElse. Shutdown
                -- items still get their done signal so the bracket cleanup
                -- completes.
                let drainRemaining = do
                      item <- atomically (tryReadTQueue q)
                      case item of
                        Nothing -> pure ()
                        Just (ITWrite _ _mack) -> drainRemaining
                        Just (ITShutdown done) -> do
                          atomically (putTMVar done ())
                drainRemaining
                pure st
            -- | Assert that a reader about to build the model's context can
            -- see the completion injection the writer has been asked to
            -- record. The expectation is dropped as soon as the writer has
            -- actually written the injection, so a read that misses it is a
            -- genuine race — the model is about to be told that a finished
            -- sub-agent is still running.
            checkVisibility msgs = do
              pending <- readTVarIO pendingInjectedTv
              unless (null pending) $ do
                let missing = [ m | m <- pending, m `notElem` msgs ]
                unless (null missing) $ do
                  atomically (modifyTVar' diagTv $ \d -> d
                    { tdInjectedTailMisses = tdInjectedTailMisses d + 1 })
                  writerLen <- readTVarIO writtenLenTv
                  let detail =
                        "injected=" <> T.pack (show (length pending))
                        <> " missingFromReader=" <> T.pack (show (length missing))
                        <> " readerLen=" <> T.pack (show (length msgs))
                        <> " writerLen=" <> T.pack (show writerLen)
                  globalLogIO ErrorS
                    (ls ("[transcript-diag] COMPLETION NOT VISIBLE TO READER: the "
                      <> "writer has been asked to record a sub-agent completion but the "
                      <> "conversation the model is given does not contain it. " <> detail))
                  appendSessionLog (Just sessionLog) "ERROR"
                    ("[transcript-diag] COMPLETION NOT VISIBLE TO READER. " <> detail)
        void $ forkIO (void (safeDaemon st0))
        -- | Remember a completion injection the writer has been asked to
        -- record but has not written yet. A read that happens before the
        -- write lands hands the model a conversation without the
        -- completion — the model then reports the sub-agent as still
        -- running while its verdict is on its way to disk.
        let notePendingInjection w =
              when (erHarness (itwEntry w) == Just completionHarnessTag) $ do
                let n = erConvLen (itwEntry w)
                    msgs = itwMessages w
                when (n > 0 && n <= length msgs) $
                  atomically (writeTVar pendingInjectedTv (take n (reverse msgs)))
        -- Close the handle: mark the writer dead so a further durable
        -- write raises 'TranscriptError' instead of hanging. The daemon
        -- thread itself is stopped by the bracket's shutdown (enqueuing a
        -- second 'ITShutdown' here would deadlock that shutdown, which
        -- waits on the daemon's ack). The writer has no other way to be
        -- stopped — it is a bare `forkIO` with no exposed 'ThreadId' — so
        -- without this the "the writer died" path is unreachable from a
        -- test. Never called in production.
        let closeHandle = atomically (writeTVar aliveRef False)
        let enqueue w = do
              notePendingInjection w
              atomically (writeTQueue q (ITWrite w Nothing))
            ackWrite w = do
              notePendingInjection w
              alive <- readTVarIO aliveRef
              if not alive
                then throwIO (TranscriptError "transcript writer daemon is dead" Nothing)
                else do
                  tv <- newEmptyTMVarIO
                  timeoutVar <- newEmptyTMVarIO
                  atomically (writeTQueue q (ITWrite w (Just tv)))
                  void $ forkIO $ do
                    threadDelay defaultAckTimeoutUs
                    void $ atomically (tryPutTMVar timeoutVar ())
                  mResult <- atomically $
                    (Right <$> takeTMVar tv)
                      `orElse` (Left <$> takeTMVar timeoutVar)
                      `orElse` (do
                         stillAlive <- readTVar aliveRef
                         if stillAlive then retry else pure (Left ()))
                  case mResult of
                    Right () -> pure ()
                    Left ()  -> do
                      stillAlive <- readTVarIO aliveRef
                      if stillAlive
                        then throwIO (TranscriptError "transcript write timed out (daemon stuck)" Nothing)
                        else throwIO (TranscriptError "transcript writer daemon died during write" Nothing)
        action IndexedTranscriptHandle
          { itwRecordAndAck = ackWrite
          , itwRecordAsync  = enqueue
          , itwReadConversation = do
              msgs <- readConversation <$> BS.readFile convPath
              checkVisibility msgs
              pure msgs
          , itwReadEntries     = readEntries entriesPath
          -- Union, never replace: a caller may widen the redaction set
          -- (adding a secret opcode it learned about) but may never narrow
          -- below the seeded floor. Narrowing would silently un-redact an
          -- opcode the codebase already declared secret.
          , itwSetSecretOps    = \ops -> modifyIORef' secretOpsRef (<> ops)
          , itwCloseTranscript = closeHandle
          , itwIsAlive = readTVarIO aliveRef
          , itwDiagnostics = readTVarIO diagTv
          , itwRecordedLength = readTVarIO writtenLenTv
          , itwLastFailure    = readTVarIO lastFailureTv
          }

-- | Read back the entries file, skipping malformed lines.
-- Exported for callers that inspect a session's audit log by path (the
-- delegation worker's handoff checkout ordering, tests).
readEntries :: FilePath -> IO [EntryRecord]
readEntries path = do
  exists <- doesFileExist path
  if not exists
    then pure []
    else do
      bs <- BS.readFile path
      let lns = filter (not . BS.null) (BS.split 0x0a bs)
      pure (mapMaybe (decode . BL.fromStrict) lns)

-- | In-memory indexed transcript handle for tests. No file IO, no daemon.
fakeIndexedTranscript :: IO (IndexedTranscriptHandle, IO ([Message], [EntryRecord]))
fakeIndexedTranscript = do
  convRef    <- newMVar ([] :: [Message])
  entriesRef <- newMVar ([] :: [EntryRecord])
  -- Mirrors the real handle's seeded default (see 'withIndexedTranscript'):
  -- a fake that started empty would let fake-backed specs pass while the
  -- real default diverged.
  secretOpsRef <- newIORef secretOpcodes
  let pushConv m = modifyMVar_ convRef (pure . (++ [m]))
      pushEntry e = modifyMVar_ entriesRef (pure . (++ [e]))
      handle w = do
        secretOps <- readIORef secretOpsRef
        written <- readMVar convRef
        let redactedMsgs = redactMessages secretOps (itwMessages w) (itwMessages w)
            writtenLen = length written
            newLen = case erKind (itwEntry w) of
              EKHarness -> erConvLen (itwEntry w)
              _ -> max 0 (erConvLen (itwEntry w) - writtenLen)
            newRedacted = take newLen (drop writtenLen redactedMsgs)
        mapM_ pushConv newRedacted
        pushEntry (itwEntry w)
  pure
    ( IndexedTranscriptHandle
        { itwRecordAndAck = handle
        , itwRecordAsync  = handle
        , itwReadConversation = readMVar convRef
        , itwReadEntries     = readMVar entriesRef
        , itwSetSecretOps    = \ops -> modifyIORef' secretOpsRef (<> ops)
        , itwCloseTranscript = pure ()
        , itwIsAlive = pure True
        , itwDiagnostics = pure emptyTranscriptDiagnostics
        , itwRecordedLength = length <$> readMVar convRef
        , itwLastFailure    = pure Nothing
        }
    , do cs <- readMVar convRef
         es <- readMVar entriesRef
         pure (cs, es)
    )

-- | How many completion messages are waiting in the sidecar file, without
-- consuming them. A non-zero count when a turn ends means a finished
-- sub-agent has no delivery scheduled: the wake-up was skipped because a
-- turn was in flight, and nothing will pick the message up until a human
-- sends the next message.
pendingCompletionCount :: SealPaths -> SessionId -> IO Int
pendingCompletionCount paths sid =
  catch @IOException
    ( do
        let sidecarPath = completionSidecarPath paths sid
        exists <- doesFileExist sidecarPath
        if not exists
          then pure 0
          else length . readConversation <$> BS.readFile sidecarPath
    )
    ( \e -> do
        globalLogIO ErrorS
          (ls ("pendingCompletionCount failed: " <> T.pack (show e)))
        pure 0
    )

-- | Redact secret material from a transcript before it is written (or handed
-- back on a read).
--
-- Three rules, all reading the same set of opcode names:
--
-- * a 'CbToolUse' argument to a secret opcode keeps only its audit fields
--   ('redactToolInput');
-- * a 'CbToolResult' of a secret @get@ is replaced by the marker;
-- * the model's own prose -- 'CbText' and 'CbThinking' -- and every other
--   text part are scrubbed of the values the model has actually seen this
--   turn ('collectSecretValues'), so a model that reads a secret and then
--   repeats it cannot persist it (#127).
--
-- The @allMsgs@ list is the raw conversation -- the copy the model is working
-- with -- and is where the known values are harvested from. Only @newMsgs@
-- are returned, redacted. Harvesting from the conversation rather than from
-- the vault means the write path needs no vault handle (and no cache): the
-- only values that can leak are the ones the model was given, and those are
-- here.
redactMessages :: Set OpName -> [Message] -> [Message] -> [Message]
redactMessages secretOps allMsgs newMsgs =
  let secretIds = buildSecretIds secretOps allMsgs
      -- Values accumulate left to right: a message is redacted with the values
      -- the model had seen by the time it produced that message. That keeps a
      -- fixed prefix redacting identically as the conversation grows -- the
      -- invariant the writer's positional diff relies on -- and is sound
      -- because a value can only be repeated after it was read.
      prefixLen = max 0 (length allMsgs - length newMsgs)
      valuesAtTail = foldl' (collect secretIds) Set.empty
                       (concatMap msgContent (take prefixLen allMsgs))
      (_, redactedNew) = mapAccumL (step secretIds) valuesAtTail newMsgs
  in redactedNew
  where
    step ids values m@(Message _ blocks) =
      let values' = foldl' (collect ids) values blocks
      in (values', redactMessage secretOps ids (Set.toList values') m)

    collect ids values block =
      values <> Set.fromList (secretValuesInBlock secretOps ids block)

-- | The tool-call ids whose RESULT may carry a vault value: a secret opcode
-- whose argument selected @get@.
--
-- Only @get@ returns vault plaintext (@put@ returns "stored", @delete@
-- "deleted", @list@ key names), and blanking those would destroy the reader's
-- ability to tell "recorded but withheld" from "not stored". When the action
-- cannot be discerned the call is treated as secret-bearing and redacted:
-- over-redacting is a nuisance, under-redacting is a leak.
buildSecretIds :: Set OpName -> [Message] -> Set ToolCallId
buildSecretIds ops = foldr go mempty
  where
    go (Message _ blocks) acc = acc <> foldr goBlock mempty blocks
      where
        goBlock (CbToolUse tcid name input) a
          | name `Set.member` ops
          , returnsSecretValue input = tcid `Set.insert` a
          | otherwise                = a
        goBlock _ a = a

-- | Did the argument name the action @get@? Anything else (absent,
-- non-string, unknown) is treated as secret-bearing.
returnsSecretValue :: Value -> Bool
returnsSecretValue (Object o) =
  case KeyMap.lookup (Key.fromText "action") o of
    Just (String act) -> act == "get"
    _                 -> True
returnsSecretValue _ = True

-- | The vault values one content block reveals to the model: the text of a
-- secret @get@ result, and the @value@ of a secret @put@ argument. These are
-- the bytes that can reappear in the model's own prose, which no structural
-- rule can locate.
--
-- Values shorter than 'minSecretValueLength' are left out: a 1-3 character
-- string would shred ordinary words and could not be told from them anyway
-- (the same bound 'Seal.Security.Scrub' uses).
secretValuesInBlock :: Set OpName -> Set ToolCallId -> ContentBlock -> [Text]
secretValuesInBlock secretOps getIds block = case block of
  CbToolUse _ name input
    | name `Set.member` secretOps -> putValue input
    | otherwise                   -> []
  CbToolResult tcid parts isErr
    | not isErr
    , tcid `Set.member` getIds -> [ t | TrpText t <- parts, longEnough t ]
    | otherwise                -> []
  _ -> []
  where
    putValue (Object o) =
      case ( KeyMap.lookup (Key.fromText "action") o
           , KeyMap.lookup (Key.fromText "value") o ) of
        (Just (String "put"), Just (String v)) | longEnough v -> [v]
        _ -> []
    putValue _ = []

    longEnough t = T.length t >= minSecretValueLength

-- | Every known value in @msgs@. Used by the debug-response sink, which scrubs
-- one response against the whole conversation that preceded it.
collectSecretValues :: Set OpName -> [Message] -> [Text]
collectSecretValues secretOps msgs =
  let ids = buildSecretIds secretOps msgs
  in Set.toList (foldl' (collect ids) Set.empty (concatMap msgContent msgs))
  where
    collect ids values block =
      values <> Set.fromList (secretValuesInBlock secretOps ids block)

-- | The shortest value worth looking for. Mirrors 'Seal.Security.Scrub'.
minSecretValueLength :: Int
minSecretValueLength = 4

-- | Replace every known secret value in @t@ with the transcript marker. A
-- text with no value is returned unchanged, byte for byte. Values are applied
-- longest-first so a value that contains another is not left half-replaced.
scrubTextValues :: [Text] -> Text -> Text
scrubTextValues values t =
  foldl' (\acc v -> T.replace v redactedSecretPlaceholder acc)
         t (sortOn (Down . T.length) values)

-- | Redaction rewrites the content blocks only: the message's origin and role
-- ride through untouched, so a redacted user message still records who sent
-- it.
redactMessage :: Set OpName -> Set ToolCallId -> [Text] -> Message -> Message
redactMessage secretOps secretIds values m@(Message _ blocks) =
  m { msgContent = map (redactBlock secretIds) blocks }
  where
    redactBlock ids (CbToolResult tcid parts isErr)
      | tcid `Set.member` ids =
          CbToolResult tcid (map blankPart parts) isErr
      | otherwise =
          CbToolResult tcid (map scrubPart parts) isErr
    -- The ARGUMENT to a secret opcode: the model passes the secret as
    -- @value@, so persisting @cbInput@ verbatim wrote it in cleartext.
    redactBlock _ (CbToolUse tcid name input) =
      CbToolUse tcid name (redactToolInput secretOps name input)
    redactBlock _ (CbText t) = CbText (scrubTextValues values t)
    redactBlock _ (CbThinking t) = CbThinking (scrubTextValues values t)
    redactBlock _ other = other

    blankPart (TrpText t)
      | not (T.null t) = TrpText redactedSecretPlaceholder
      | otherwise      = TrpText t

    scrubPart (TrpText t) = TrpText (scrubTextValues values t)

-- | The marker that replaces secret material in any record. One literal, so
-- the transcript, the search snippet and the web view cannot drift.
redactedSecretPlaceholder :: Text
redactedSecretPlaceholder = "<redacted:secret>"

-- | Redact a transcript entry's tool input before it is written to
-- @entries.jsonl@.
--
-- The dispatcher records every invocation's argument in @erMeta."input"@,
-- verbatim, and the gate's evidence entries carry it too. This is the sole
-- encoder of entry records, so redacting here covers every producer at once.
--
-- The opcode name is read from the entry itself (@erMeta."op"."name"@), which
-- every producer stamps today. That is an invariant, not a guarantee, so the
-- lookup FAILS CLOSED: when the name is absent or not a string, @input@ is
-- dropped entirely. A future producer that forgets the name then loses an
-- audit field instead of leaking a secret.
redactEntryMeta :: Set OpName -> EntryRecord -> EntryRecord
redactEntryMeta secretOps e =
  case opNameOf (erMeta e) of
    Nothing -> e { erMeta = Map.delete "input" (erMeta e) }
    Just nm -> e { erMeta = Map.adjust (redactToolInput secretOps nm) "input" (erMeta e) }
  where
    opNameOf meta = case Map.lookup "op" meta of
      Just (Object o) -> case KeyMap.lookup (Key.fromText "name") o of
        Just (String n) -> Just (OpName n)
        _               -> Nothing
      _ -> Nothing

-- | A tool-call argument on its way into a durable or rendered record:
-- redacted when the opcode accepts or returns secret material, verbatim
-- otherwise. Every copy of a tool call that outlives the turn goes through
-- this one rule.
redactToolInput :: Set OpName -> OpName -> Value -> Value
redactToolInput secretOps name input
  | name `Set.member` secretOps = redactSecretInput input
  | otherwise                   = input

-- | The argument fields that may survive redaction: what was done, to which
-- key, and (when the model supplied one) the withheld value.
--
-- This is a CONSTRUCTION, not a map over the input: the output is a fresh
-- object holding only allow-listed pairs. Mapping and keeping the input's
-- keys would let a model persist a secret as a field NAME
-- (@{"ghp_canary": 1}@), which no value-level redaction can catch.
--
-- The set is an allow-list on purpose. Deny-listing @value@ would mean the
-- next field added to SECRET_MANAGE -- or invented by the model -- silently
-- becomes a new leak.
secretInputAuditKeys :: Set Text
secretInputAuditKeys = Set.fromList ["action", "name", "value"]

-- | The @action@ values SECRET_MANAGE accepts ('Seal.ISA.Ops.Secret'). An
-- @action@ outside this set is redacted: a model that typed the secret into
-- the wrong field must not have it preserved because the field is trusted.
secretInputActions :: Set Text
secretInputActions = Set.fromList ["get", "put", "delete", "list"]

-- | Longest @name@ kept verbatim. Vault key names are short; a very long
-- string is not a key name.
secretInputMaxNameChars :: Int
secretInputMaxNameChars = 128

-- | Redact a secret opcode's tool-call argument for persistence.
--
-- Keeps 'secretInputAuditKeys' when their values are plausible audit values,
-- and drops every other key entirely. @value@ is emitted as the placeholder
-- and only when the input had one, so @get@ renders without it and @put@
-- renders with it -- matching what the operator sees.
redactSecretInput :: Value -> Value
redactSecretInput v =
  case v of
    Object o -> Object (KeyMap.fromList (concatMap keep (KeyMap.toList o)))
    -- A bare string could be the secret itself.
    _        -> String redactedSecretPlaceholder
  where
    hadValue = case v of
      Object o -> KeyMap.member (Key.fromText "value") o
      _        -> False

    keep :: (Key.Key, Value) -> [(Key.Key, Value)]
    keep (k, fieldValue) =
      let keyName = Key.toText k
      in case (keyName, asText fieldValue) of
           ("value", _) | hadValue -> [(k, String redactedSecretPlaceholder)]
           (name, Just t)
             | name `Set.member` secretInputAuditKeys
             , plausible name t -> [(k, String t)]
           _ -> []

    plausible :: Text -> Text -> Bool
    plausible "action" t = t `Set.member` secretInputActions
    plausible "name"   t = T.length t <= secretInputMaxNameChars
    plausible _        _ = False

    asText :: Value -> Maybe Text
    asText (String t) = Just t
    asText _          = Nothing

-- | A neutral baseline envelope used when no prior envelope exists (the
-- first request). Mirrors 'Seal.Transcript.Reconstruct.defaultEnv'.
defaultEnv :: Envelope
defaultEnv = Envelope (ModelId "") Nothing [] ToolAuto 0

-- | Compute the minimal 'EnvelopeDelta' that, when applied to the prior
-- envelope, yields the next envelope. 'Nothing' fields mean "inherit" — so
-- a field that's unchanged from the prior is emitted as 'Nothing' and
-- omitted from the on-disk JSON entirely. When there is no prior envelope
-- (the first request), the full delta is returned so reconstruction has a
-- baseline to fold from.
minimalDelta :: Maybe Envelope -> Envelope -> Maybe EnvelopeDelta
minimalDelta mPrior next = case mPrior of
  Nothing -> Just EnvelopeDelta
    { edModel = Just (envModel next)
    , edSystem = Just (envSystem next)
    , edTools = Just (envTools next)
    , edToolChoice = Just (envToolChoice next)
    , edMaxTokens = Just (envMaxTokens next)
    }
  Just prior ->
    let d = EnvelopeDelta
          { edModel = if envModel next == envModel prior then Nothing else Just (envModel next)
          , edSystem = if envSystem next == envSystem prior then Nothing else Just (envSystem next)
          , edTools = if envTools next == envTools prior then Nothing else Just (envTools next)
          , edToolChoice = if envToolChoice next == envToolChoice prior then Nothing else Just (envToolChoice next)
          , edMaxTokens = if envMaxTokens next == envMaxTokens prior then Nothing else Just (envMaxTokens next)
          }
    in if d == emptyEnvelopeDelta then Nothing else Just d

-- | The sidecar file for agent completion messages. Each line is a
-- JSON-encoded 'Message' (user role, text content). The turn engine reads
-- and clears this file at the start of each turn, injecting the messages
-- into the conversation. This avoids interfering with the single-writer
-- daemon's in-memory diff state during the ongoing turn.
completionSidecarPath :: SealPaths -> SessionId -> FilePath
completionSidecarPath paths sid = sessionDir paths sid </> "agent-completions.jsonl"

-- | Append a completion message to the sidecar file. Called from forked
-- child threads when a subagent completes. The message is a plain text
-- string (the 'completionMessage' from the opcode layer). It is encoded as
-- a JSON 'Message' (user role, 'CbText' content) so the turn engine can
-- decode and inject it directly. IO errors are swallowed (best-effort).
appendCompletionToSidecar :: SealPaths -> SessionId -> Text -> IO ()
appendCompletionToSidecar paths sid text =
  catch @IOException
    ( do
        let sidecarPath = completionSidecarPath paths sid
            flags = defaultFileFlags { append = True, creat = Just (0o600 :: FileMode) }
        fd <- openFd sidecarPath ReadWrite flags
        let msg = Message User [CbText text]
            bs = encodeConvLine (ConvLine msg) <> "\n"
        BSU.unsafeUseAsCStringLen bs $ \(ptr, len) -> do
          _ <- fdWriteBuf fd (castPtr ptr) (fromIntegral len)
          pure ()
        fileSynchronise fd
        closeFd fd
    )
    ( \e -> globalLogIO ErrorS
              (ls ("appendCompletionToSidecar failed: " <> T.pack (show e)))
    )

-- | Read and clear the completion sidecar file. Returns the 'Message' list
-- (user-role messages from completed subagents). The file is atomically
-- renamed to a temp file, read, and deleted — so concurrent appends during
-- the read don't lose messages (they go to the new sidecar file). Called
-- by the turn engine at the start of each turn.
readAndClearCompletions :: SealPaths -> SessionId -> IO [Message]
readAndClearCompletions paths sid =
  catch @IOException
    ( do
        let sidecarPath = completionSidecarPath paths sid
        exists <- doesFileExist sidecarPath
        if not exists
          then pure []
          else do
            -- Atomic rename so concurrent appends go to a new file
            let tmpPath = sidecarPath <> ".read"
            System.Directory.renameFile sidecarPath tmpPath
            raw <- BS.readFile tmpPath
            System.Directory.removeFile tmpPath
            pure (readConversation raw)
    )
    ( \e -> do
        globalLogIO ErrorS
          (ls ("readAndClearCompletions failed: " <> T.pack (show e)))
        pure []
    )

-- | The last element of a list, if it has one. Total: no partial
-- functions, so the invariant check can run on every write.
lastOf :: [a] -> Maybe a
lastOf [] = Nothing
lastOf [x] = Just x
lastOf (_ : xs) = lastOf xs

-- | The element at a 0-based index, if the list is long enough. Total.
elementAt :: Int -> [a] -> Maybe a
elementAt n _ | n < 0 = Nothing
elementAt 0 (x : _) = Just x
elementAt n (_ : xs) = elementAt (n - 1) xs
elementAt _ [] = Nothing
