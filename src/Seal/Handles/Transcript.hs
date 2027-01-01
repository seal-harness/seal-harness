{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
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
  , recordSessionNoticeEntry
  ) where

import Control.Concurrent (forkIO, threadDelay)
import Control.Concurrent.MVar
import Control.Concurrent.STM
  ( TMVar, atomically, newEmptyTMVarIO, newTQueueIO, newTVarIO
  , modifyTVar', orElse, putTMVar, readTQueue, readTVar, readTVarIO, retry
  , takeTMVar, tryPutTMVar, tryReadTQueue, writeTQueue, writeTVar )
import Control.Exception (bracket, catch, IOException, SomeException, throwIO)
import Control.Monad (void, foldM, unless, when)
import Data.Aeson (decode)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.ByteString.Unsafe qualified as BSU
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Set (Set)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Time (getCurrentTime)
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
import Seal.Harness.Id (harnessIdToText, newHarnessId)
import Seal.Core.Types (OpName, ToolCallId, ModelId (..), SessionId)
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

completionHarnessTag :: Text
completionHarnessTag = "subagent-completion"

data TranscriptHandle = TranscriptHandle
  { recordAndAck :: TranscriptEntry -> IO ()
  , recordAsync :: TranscriptEntry -> IO ()
  , closeTranscript :: IO ()
  }

data Item
  = Write TranscriptEntry (Maybe (TMVar ()))
  | Shutdown (TMVar ())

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
      drain fd = do
        next <- atomically (tryReadTQueue q)
        case next of
          Nothing -> pure ()
          Just (Write e mack) -> writeEntry fd e >> ack mack >> drain fd
          Just (Shutdown done) -> atomically (putTMVar done ()) >> drain fd
      daemon fd = do
        item <- atomically (readTQueue q)
        case item of
          Write e mack -> writeEntry fd e >> ack mack >> daemon fd
          Shutdown done -> drain fd >> atomically (putTMVar done ())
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

data IndexedTranscriptWrite = IndexedTranscriptWrite
  { itwMessages :: [Message]
  , itwEntry    :: EntryRecord
  }

data IndexedTranscriptHandle = IndexedTranscriptHandle
  { itwRecordAndAck :: IndexedTranscriptWrite -> IO ()
  , itwRecordAsync  :: IndexedTranscriptWrite -> IO ()
  , itwReadConversation :: IO [Message]
  , itwReadEntries     :: IO [EntryRecord]
  , itwSetSecretOps    :: Set OpName -> IO ()
  , itwCloseTranscript :: IO ()
  , itwIsAlive :: IO Bool
  , itwDiagnostics :: IO TranscriptDiagnostics
  , itwRecordedLength :: IO Int
  , itwLastFailure :: IO (Maybe SomeException)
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
  , tdDesyncEvents :: Int
  , tdDesyncDroppedMessages :: Int
  }
  deriving stock (Eq, Show)

emptyTranscriptDiagnostics :: TranscriptDiagnostics
emptyTranscriptDiagnostics = TranscriptDiagnostics
  { tdInjectedTailMisses = 0
  , tdDesyncEvents = 0
  , tdDesyncDroppedMessages = 0
  }

defaultAckTimeoutUs :: Int
defaultAckTimeoutUs = 30_000_000

data IndexedTranscriptState = IndexedTranscriptState
  { itsConvFd :: Fd
  , itsEntriesFd :: Fd
  , itsConvIdxFd :: Fd
  , itsWritten :: [Message]
  , itsSecretOpsRef :: IORef (Set OpName)
  , itsPriorEnv :: Maybe Envelope
  }

data IndexedTranscriptItem
  = ITWrite IndexedTranscriptWrite (Maybe (TMVar ()))
  | ITShutdown (TMVar ())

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
            newLen = case erKind entry of
              EKHarness -> erConvLen entry
              _ -> max 0 (erConvLen entry - writtenLen)
            new = take newLen (drop writtenLen redactedMsgs)
        checkAlignment st redactedMsgs entry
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
        let (entry', mNextEnv) = case erKind entry of
              EKRequest -> case erEnvelope entry of
                Just delta ->
                  let baseline = fromMaybe defaultEnv (itsPriorEnv st)
                      nextEnv = applyDelta baseline delta
                      minimal = minimalDelta (itsPriorEnv st) nextEnv
                  in (entry { erEnvelope = minimal }, Just nextEnv)
                Nothing -> (entry, itsPriorEnv st)
              _ -> (entry, itsPriorEnv st)
        writeFd (itsEntriesFd st) (encodeEntryRecordRaw entry' <> "\n")
        fileSynchronise (itsEntriesFd st)
        let st' = st { itsWritten = itsWritten st <> new, itsPriorEnv = mNextEnv }
        atomically (writeTVar writtenLenTv (length (itsWritten st')))
        when (erHarness entry == Just completionHarnessTag) $
          atomically (writeTVar pendingInjectedTv [])
        pure st'
      checkAlignment st redactedMsgs entry = do
        let writtenLen = length (itsWritten st)
            isHarness = erKind entry == EKHarness
            carriesMessages = not (null redactedMsgs)
            sameConversation =
              carriesMessages
              && not (null (itsWritten st))
              && elementAt 0 redactedMsgs == elementAt 0 (itsWritten st)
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
  existingConv <- do
    exists <- doesFileExist convPath
    if exists
      then readConversation <$> BS.readFile convPath
      else pure []
  convExists <- doesFileExist convPath
  idxExists  <- doesFileExist idxPath
  if convExists && not idxExists
    then void (buildIndex convPath idxPath)
    else when (not convExists && not idxExists) $ do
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
        secretOpsRef <- newIORef Set.empty
        lastFailureTv <- newTVarIO Nothing
        let st0 = IndexedTranscriptState convFd entriesFd idxFd existingConv secretOpsRef Nothing
            safeDaemon st =
              daemon st `catch` \e -> do
                atomically (writeTVar lastFailureTv (Just e))
                atomically (writeTVar aliveRef False)
                globalLogIO ErrorS ("[transcript] writer daemon died: " <> ls (T.pack (show (e :: SomeException))))
                let drainRemaining = do
                      item <- atomically (tryReadTQueue q)
                      case item of
                        Nothing -> pure ()
                        Just (ITWrite _ _mack) -> drainRemaining
                        Just (ITShutdown done) -> do
                          atomically (putTMVar done ())
                drainRemaining
                pure st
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
        let notePendingInjection w =
              when (erHarness (itwEntry w) == Just completionHarnessTag) $ do
                let n = erConvLen (itwEntry w)
                    msgs = itwMessages w
                when (n > 0 && n <= length msgs) $
                  atomically (writeTVar pendingInjectedTv (take n (reverse msgs)))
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
          , itwSetSecretOps    = writeIORef secretOpsRef
          , itwCloseTranscript = closeHandle
          , itwIsAlive = readTVarIO aliveRef
          , itwDiagnostics = readTVarIO diagTv
          , itwRecordedLength = readTVarIO writtenLenTv
          , itwLastFailure    = readTVarIO lastFailureTv
          }

readEntries :: FilePath -> IO [EntryRecord]
readEntries path = do
  exists <- doesFileExist path
  if not exists
    then pure []
    else do
      bs <- BS.readFile path
      let lns = filter (not . BS.null) (BS.split 0x0a bs)
      pure (mapMaybe (decode . BL.fromStrict) lns)

recordSessionNoticeEntry :: IndexedTranscriptHandle -> Text -> IO ()
recordSessionNoticeEntry tHandle sentence = do
  now <- getCurrentTime
  hid <- newHarnessId
  let entry = EntryRecord
        { erId = harnessIdToText hid
        , erTimestamp = now
        , erKind = EKHarness
        , erConvLen = 0
        , erEnvelope = Nothing
        , erUsage = Nothing
        , erStop = Nothing
        , erDurationMs = Nothing
        , erHarness = Just "session-notice"
        , erCorrelation = Nothing
        , erMeta = Map.fromList [("sessionNotice", A.String sentence)]
        }
  itwRecordAndAck tHandle (IndexedTranscriptWrite [] entry)

fakeIndexedTranscript :: IO (IndexedTranscriptHandle, IO ([Message], [EntryRecord]))
fakeIndexedTranscript = do
  convRef    <- newMVar ([] :: [Message])
  entriesRef <- newMVar ([] :: [EntryRecord])
  secretOpsRef <- newIORef Set.empty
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
        , itwSetSecretOps    = writeIORef secretOpsRef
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

redactMessages :: Set OpName -> [Message] -> [Message] -> [Message]
redactMessages secretOps allMsgs newMsgs =
  let secretIds = buildSecretIds secretOps allMsgs
  in map (redactMessage secretIds) newMsgs
  where
    buildSecretIds :: Set OpName -> [Message] -> Set ToolCallId
    buildSecretIds ops = foldr go mempty
      where
        go (Message _ blocks) acc = acc <> foldr goBlock mempty blocks
          where
            goBlock (CbToolUse tcid name _) a
              | name `Set.member` ops = tcid `Set.insert` a
              | otherwise             = a
            goBlock _ a = a

    redactMessage :: Set ToolCallId -> Message -> Message
    redactMessage secretIds m@(Message _ blocks) =
      m { msgContent = map (redactBlock secretIds) blocks }
      where
        redactBlock ids (CbToolResult tcid parts isErr)
          | tcid `Set.member` ids = CbToolResult tcid (map redactPart parts) isErr
          | otherwise             = CbToolResult tcid parts isErr
        redactBlock _ other = other

        redactPart (TrpText t)
          | not (T.null t) = TrpText "<redacted:secret>"
          | otherwise      = TrpText t

defaultEnv :: Envelope
defaultEnv = Envelope (ModelId "") Nothing [] ToolAuto 0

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

completionSidecarPath :: SealPaths -> SessionId -> FilePath
completionSidecarPath paths sid = sessionDir paths sid </> "agent-completions.jsonl"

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

readAndClearCompletions :: SealPaths -> SessionId -> IO [Message]
readAndClearCompletions paths sid =
  catch @IOException
    ( do
        let sidecarPath = completionSidecarPath paths sid
        exists <- doesFileExist sidecarPath
        if not exists
          then pure []
          else do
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

elementAt :: Int -> [a] -> Maybe a
elementAt n _ | n < 0 = Nothing
elementAt 0 (x : _) = Just x
elementAt n (_ : xs) = elementAt (n - 1) xs
elementAt _ [] = Nothing
