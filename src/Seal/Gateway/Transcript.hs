{-# LANGUAGE OverloadedStrings #-}
-- | Shared transcript-reading logic: read a session's on-disk transcript
-- (legacy @transcript.jsonl@ or the two-file @conversation.jsonl@ +
-- @entries.jsonl@) and convert it to the frontend's TranscriptEntry JSON
-- shape. Used by both the HTTP GET seed ('Seal.Gateway.API.handleTranscript')
-- and the WS broadcast path ('Seal.Gateway.Send' pushes new entries via the
-- broker after a turn completes). Extracted to a leaf module to avoid the
-- circular dependency between 'Seal.Gateway.API' (which imports
-- 'Seal.Gateway.Send') and 'Seal.Gateway.Send' (which needs the transcript
-- reader for broadcasting).
module Seal.Gateway.Transcript
  ( readTranscriptEntries
  , readTranscriptEntriesTimed
  , readTranscriptEntriesLimited
  , ReadLimit (..)
  , limitFromMaybe
  , TranscriptSource (..)
  , TranscriptTimings (..)
  , renderServerTiming
  , setEncodeMs
  , firstUserMessageSnippet
  , firstUserMessageSnippetFast
  , sessionEntryFactsFast
  , SessionEntryFacts (..)
  , showIso
  , reconEntryToFrontend
  , reconEntriesToFrontend
  , teLineToFrontend
  , convLineToFrontend
  , trailingConvEntries
  ) where

import Data.Aeson (Value (..), object, (.=))
import Control.Exception (catch, SomeException)
import Data.Aeson qualified as A
import Data.Aeson.Key (Key)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe, listToMaybe, mapMaybe)
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Debug.Trace (trace)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (UTCTime, defaultTimeLocale, diffUTCTime, formatTime, getCurrentTime)
import Data.Vector qualified as V
import System.Directory (doesFileExist)
import System.Posix.Process (getProcessID)
import System.Process (readProcess)

import Katip (Severity (DebugS), ls)
import Seal.Logging.Global (globalLogIO)
import Seal.Config.Paths
  (SealPaths, sessionConversationPath
  , sessionEntriesPath, sessionTranscriptPath
  , SessionTranscriptFiles (..), sessionTranscriptDir)
import Seal.Core.Types (SessionId)
import Seal.Providers.Class (ContentBlock (..), Message (..), Role (..), Usage (..))
import Seal.Transcript.ConvIndex
  (convLineCount, ensureIndex, readConvLinesRaw)
import Seal.Transcript.Entries (EntryRecord (..), EntryKind (..))
import Seal.Transcript.ToolTally (ToolTally (..), sumTallies, tallyFromMeta)
import Seal.Transcript.Reconstruct (reconstructStreaming, reconstructStreamingPage)
import Seal.Transcript.Types (Direction (..), TranscriptEntry (..))
import Seal.Util.StrictIO (readFileTextStrict, streamFirstMatch)

-- | Read RSS (resident set size) for the current process. On Linux,
-- reads @VmRSS@ from @/proc/self/status@. On macOS (no @/proc@), shells
-- out to @ps -o rss= -p <pid>@. Returns "N/A" if both fail. Used for
-- debug logging to track memory growth at key transcript-read phases.
vmRSS :: IO Text
vmRSS = do
  exists <- doesFileExist "/proc/self/status"
  if exists
    then do
      raw <- readFileTextStrict "/proc/self/status"
      pure $ case [l | l <- T.lines raw, T.isPrefixOf "VmRSS:" l] of
        (l : _) -> T.strip l
        []      -> "N/A"
    else vmRSSMacOS `catch` \(_ :: SomeException) -> pure "N/A"

-- | macOS fallback: use @ps@ to get RSS for the current PID.
vmRSSMacOS :: IO Text
vmRSSMacOS = do
  pid <- getProcessID
  rss <- readProcess "ps" ["-o", "rss=", "-p", show pid] ""
  pure (T.strip (T.pack rss))

-- | How much of the transcript to read. Replaces the old @Maybe Int@
-- parameter (where @Just n@ meant "last N" and @Nothing@ meant "all").
data ReadLimit
  = ReadAll    -- ^ read every entry (no limit)
  | ReadLastN Int  -- ^ read only the last N entries
  | ReadFirstN Int -- ^ read only the first N entries (for scroll-to-top)
  deriving (Eq, Show)

-- | Convert a legacy @Maybe Int@ (where @Just n@ = last N, @Nothing@ = all)
-- to a 'ReadLimit'. Callers that previously passed @Maybe Int@ can use this
-- for a minimal diff.
limitFromMaybe :: Maybe Int -> ReadLimit
limitFromMaybe Nothing  = ReadAll
limitFromMaybe (Just n) = ReadLastN n

-- | Which on-disk source produced the entries. Surfaced in 'TranscriptTimings'
-- so the @Server-Timing@ header can name the path the request took.
data TranscriptSource
  = TSMissing      -- ^ no transcript file exists
  | TSLegacy       -- ^ legacy @transcript.jsonl@
  | TSConvEntries  -- @conversation.jsonl@ + @entries.jsonl@ (reconstructed)
  | TSConvOnly     -- @conversation.jsonl@ only (no entries sidecar)
  deriving (Eq, Show)

-- | Per-phase timings for a single 'readTranscriptEntries' call, in
-- milliseconds. Phase durations are measured with 'getCurrentTime' (wall
-- clock); for the small file sizes typical of a transcript, GHC's wall
-- clock has enough resolution. Phases are exclusive of each other EXCEPT
-- @ttTotal@, which spans the entire call. A phase that didn't run (e.g.
-- @ttReconstruct@ when the legacy path was taken) is 0.
data TranscriptTimings = TranscriptTimings
  { ttSource       :: TranscriptSource
  , ttEntryCount   :: Int           -- ^ number of frontend entries returned
  , ttFileReadMs   :: Integer       -- ^ time spent in 'TIO.readFile' (conv + entries files combined)
  , ttParseMs      :: Integer       -- ^ 'A.decode' of every line (both files combined)
  , ttReconstructMs :: Integer      -- @'reconstruct' (two-file path only)
  , ttRewriteMs    :: Integer        -- 'teLineToFrontend' / 'reconEntryToFrontend' / 'convLineToFrontend'
  , ttEncodeMs     :: Integer        -- ^ 'A.encode' of the frontend [Value] (set by 'handleTranscript', 0 for the bare reader)
  , ttTotalMs      :: Integer       -- ^ wall-clock total of the whole call
  }

-- | Format a 'TranscriptTimings' as a @Server-Timing@ header value per
-- <https://www.w3.org/TR/server-timing/>. Each phase is a separate
-- comma-separated token with a short name, a numeric @dur@ (milliseconds,
-- 3-decimal precision in the spec but we emit integers), and a @desc@
-- naming the phase. The frontend parses these via @performance.getEntriesByName@
-- or by reading the @Server-Timing@ response header directly.
--
-- Example output:
--   @tt;dur=42;desc="total", fr;dur=3;desc="file-read", pr;dur=18;desc="parse", rc;dur=12;desc="reconstruct", rw;dur=4;desc="rewrite", en;dur=8;desc="encode", src;desc="conv+entries", n;desc="127"@
renderServerTiming :: TranscriptTimings -> BC.ByteString
renderServerTiming t =
  let phase name ms desc =
        BC.pack name <> ";dur=" <> BC.pack (show ms) <> ";desc=\"" <> BC.pack desc <> "\""
      tag name desc = BC.pack name <> ";desc=\"" <> BC.pack desc <> "\""
      srcDesc = case ttSource t of
        TSMissing      -> "missing"
        TSLegacy       -> "legacy"
        TSConvEntries  -> "conv+entries"
        TSConvOnly     -> "conv-only"
      parts =
        [ phase "tt" (ttTotalMs t)       "total"
        , phase "fr" (ttFileReadMs t)    "file-read"
        , phase "pr" (ttParseMs t)        "parse"
        , phase "rc" (ttReconstructMs t) "reconstruct"
        , phase "rw" (ttRewriteMs t)      "rewrite"
        , phase "en" (ttEncodeMs t)       "encode"
        , tag  "src" srcDesc
        , tag  "n"   (show (ttEntryCount t))
        ]
  in BC.intercalate ", " parts

-- | Set the encode-phase duration + bump the total to span read+encode.
-- 'handleTranscript' uses this after timing 'A.encode' so the @en@ token
-- reflects the JSON-serialization cost (which dominates for transcripts
-- carrying large web_fetch / shell-output tool_result blocks) and @tt@
-- reflects the full read+encode cost.
setEncodeMs :: Integer -> Integer -> TranscriptTimings -> TranscriptTimings
setEncodeMs encodeMs totalMs tt = tt { ttEncodeMs = encodeMs, ttTotalMs = totalMs }

-- | Read a session's transcript as the frontend's TranscriptEntry JSON shape.
-- Returns @[]@ for a missing/invalid session. Discards timing information;
-- see 'readTranscriptEntriesTimed' for the instrumented variant.
readTranscriptEntries
  :: SealPaths -> Text -> String -> SessionId -> IO [Value]
readTranscriptEntries paths model fallbackTs sid =
  fst <$> readTranscriptEntriesTimed paths model fallbackTs sid ReadAll

-- | Like 'readTranscriptEntries' but accepts a 'ReadLimit' to cap the
-- number of entries returned. Delegates to 'readTranscriptEntriesTimed';
-- discards timing information.
readTranscriptEntriesLimited
  :: ReadLimit -> SealPaths -> Text -> String -> SessionId -> IO [Value]
readTranscriptEntriesLimited lim paths model fallbackTs sid =
  fst <$> readTranscriptEntriesTimed paths model fallbackTs sid lim

-- | Instrumented variant of 'readTranscriptEntries': returns the frontend
-- values alongside per-phase wall-clock timings. Used by the @/transcript@
-- HTTP handler to emit a @Server-Timing@ header; other callers (broadcast,
-- snippet helpers) can use the plain 'readTranscriptEntries' and ignore the
-- overhead of timing capture.
--
-- When the limit is @'Just' n@, only the last @n@ entries are processed
-- (reconstructed + rewritten), avoiding O(all entries) work when the
-- caller only needs a page. The total count is still computed from the
-- entries file so the caller can report @hasMore@.
readTranscriptEntriesTimed
  :: SealPaths -> Text -> String -> SessionId -> ReadLimit -> IO ([Value], TranscriptTimings)
readTranscriptEntriesTimed paths model fallbackTs sid rlim = do
  tStart <- getCurrentTime
  -- Every path below comes from ONE resolved directory, so a sub-agent's
  -- transcript is read where it actually lives (under the parent that started
  -- it) and its conversation index cannot point somewhere else. Resolving
  -- once also means the fallback scan runs at most once per read.
  SessionTranscriptFiles{ stfLegacy = legacyPath, stfConversation = convPath
                        , stfEntries = entriesPath, stfIndex = idxPath
                        } <- sessionTranscriptDir paths sid
  legacyExists <- doesFileExist legacyPath
  convExists   <- doesFileExist convPath
  if legacyExists
    then do
      tFr0 <- getCurrentTime
      raw <- readFileTextStrict legacyPath
      tFr1 <- getCurrentTime
      tPr0 <- getCurrentTime
      let vals = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                          (filter (not . T.null) (T.lines raw))
      tPr1 <- getCurrentTime
      tRw0 <- getCurrentTime
      let frontend = map teLineToFrontend vals
          limited = case rlim of
            ReadAll     -> frontend
            ReadLastN n -> drop (max 0 (length frontend - n)) frontend
            ReadFirstN n -> take n frontend
      tRw1 <- getCurrentTime
      tEnd <- getCurrentTime
      let tt = TranscriptTimings
            { ttSource        = TSLegacy
            , ttEntryCount    = length frontend
            , ttFileReadMs    = ms tFr0 tFr1
            , ttParseMs       = ms tPr0 tPr1
            , ttReconstructMs = 0
            , ttRewriteMs     = ms tRw0 tRw1
            , ttEncodeMs      = 0
            , ttTotalMs       = ms tStart tEnd
            }
      pure (limited, tt)
    else if convExists
      then do
        entriesExist <- doesFileExist entriesPath
        if entriesExist
          then do
            -- Indexed path: read entries.jsonl fully (small file), then
            -- read conversation lines on demand via the index.
            tFr2 <- getCurrentTime
            eraw <- readFileTextStrict entriesPath
            tFr3 <- getCurrentTime
            tPr2 <- getCurrentTime
            let evs = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                               (filter (not . T.null) (T.lines eraw)) :: [EntryRecord]
            tPr3 <- getCurrentTime
            -- Ensure the conversation index exists and is current. The
            -- index lives beside the transcript, in the same resolved dir.
            rssIdx0 <- vmRSS
            tIdx0 <- getCurrentTime
            idxResult <- ensureIndex convPath idxPath
            tIdx1 <- getCurrentTime
            rssIdx1 <- vmRSS
            globalLogIO DebugS $ ls $ "[transcript] ensureIndex " <> show idxResult
                     <> " (" <> show (ms tIdx0 tIdx1 :: Integer) <> "ms) rss=" <> T.unpack rssIdx0 <> " -> " <> T.unpack rssIdx1
            -- Trailing conv entries: read lines [maxConvLen..totalLines) via index
            totalLines <- convLineCount idxPath
            let maxConvLen = if null evs then 0 else maximum (map erConvLen evs)
                trailingCount = totalLines - maxConvLen
            -- Split the limit between reconstructed entries and trailing
            -- conv entries.
            --
            -- 'ReadLastN': trailing entries are the most recent activity
            -- (they have no entry records), so they get priority: allocate
            -- up to half the limit to trailing, the rest to reconstruction.
            -- Without this, a limit fully consumed by reconstructed entries
            -- starves the trailing range — the user sees old entries instead
            -- of the end of the session.
            --
            -- 'ReadFirstN': prioritize reconstructed entries from the
            -- beginning. Only read trailing lines if there aren't enough
            -- entry records to fill the limit. Trailing lines are read from
            -- the START of the trailing range (the earliest ones), not the
            -- end.
            let (reconLimit, trailingLimit, fromBeginning) = case rlim of
                  ReadLastN n | n > 0 ->
                    let trailingBudget = min n (min trailingCount (n `div` 2))
                        reconBudget = n - trailingBudget
                    in (Just reconBudget, trailingBudget, False)
                  ReadFirstN n | n > 0 ->
                    let reconBudget = min n (length evs)
                        trailingBudget = max 0 (n - reconBudget)
                    in (Just reconBudget, min trailingBudget trailingCount, True)
                  _ -> (Nothing, trailingCount, False)
            -- Stream-reconstruct: use paginated variant when a limit is
            -- specified (only process the last N entries' conversation lines)
            rssRecon0 <- vmRSS
            tRc0 <- getCurrentTime
            (reconstructed, reconStartIdx) <- case reconLimit of
              Just n | n > 0 && n < length evs ->
                let start = if fromBeginning then 0 else length evs - n
                in (, start) <$> reconstructStreamingPage convPath idxPath evs start n
              _ -> (, 0) <$> reconstructStreaming convPath idxPath evs
            let reconFrontend = reconEntriesToFrontend reconStartIdx reconstructed
            -- Read trailing conv lines. For ReadLastN, read the LAST
            -- trailingLimit lines (most recent). For ReadFirstN, read the
            -- FIRST trailingLimit lines (earliest, right after the entries).
            let trailingStart = if fromBeginning
                                then 0
                                else max 0 (trailingCount - trailingLimit)
            trailing <- if trailingCount > 0 && trailingLimit > 0
              then do
                let readStart = maxConvLen + trailingStart
                    readEnd = maxConvLen + min trailingCount (trailingStart + trailingLimit)
                globalLogIO DebugS $ ls $ "[transcript] trailing-read readStart=" <> show readStart <> " readEnd=" <> show readEnd <> " (convLines " <> show readStart <> ".." <> show (readEnd - 1) <> ")"
                eTrailingVals <- readConvLinesRaw convPath idxPath readStart readEnd
                let trailingVals = case eTrailingVals of
                      Right vs -> vs
                      Left err -> trace ("[transcript] trailing-read ERROR: " <> T.unpack err) []
                globalLogIO DebugS $ ls $ "[transcript] trailing-read got " <> show (length trailingVals) <> " values"
                pure (trailingConvEntries model fallbackTs (maxConvLen + trailingStart) trailingVals)
              else do
                globalLogIO DebugS $ ls $ "[transcript] trailing-read SKIPPED trailingCount=" <> show trailingCount <> " trailingLimit=" <> show trailingLimit
                pure []
            let frontend = reconFrontend <> trailing
            rssRecon1 <- vmRSS
            tRc1 <- getCurrentTime
            tEnd <- getCurrentTime
            globalLogIO DebugS $ ls $ "[transcript] conv+entries sid=" <> show sid
                     <> " evs=" <> show (length evs)
                     <> " totalLines=" <> show totalLines
                     <> " maxConvLen=" <> show maxConvLen
                     <> " trailingCount=" <> show trailingCount
                    <> " rlim=" <> show rlim
                     <> " reconLimit=" <> show reconLimit
                     <> " trailingLimit=" <> show trailingLimit
                     <> " reconFrontend=" <> show (length reconFrontend)
                     <> " trailing=" <> show (length trailing)
                     <> " frontend=" <> show (length frontend)
                     <> " rss=" <> T.unpack rssRecon0 <> " -> " <> T.unpack rssRecon1
                     <> " idxMs=" <> show (ms tIdx0 tIdx1 :: Integer)
            let tt = TranscriptTimings
                  { ttSource        = TSConvEntries
                  , ttEntryCount    = length evs + trailingCount
                  , ttFileReadMs    = ms tFr2 tFr3
                  , ttParseMs       = ms tPr2 tPr3
                  , ttReconstructMs = ms tRc0 tRc1
                  , ttRewriteMs     = 0
                  , ttEncodeMs      = 0
                  , ttTotalMs       = ms tStart tEnd
                  }
            pure (frontend, tt)
          else do
            -- Conv-only path: no entries.jsonl. Use the index to read
            -- conversation lines in batches instead of the full file.
            _ <- ensureIndex convPath idxPath
            totalLines <- convLineCount idxPath
            -- Apply limit: read only the needed lines.
            let (readStart, readCount) = case rlim of
                  ReadLastN n | n >= 0 && n < totalLines -> (totalLines - n, n)
                  ReadFirstN n | n >= 0 && n < totalLines -> (0, n)
                  _ -> (0, totalLines)
            tRw0 <- getCurrentTime
            eMsgs <- readConvLinesRaw convPath idxPath readStart (readStart + readCount)
            let msgVals = case eMsgs of
                  Right vs -> vs
                  Left _ -> []
                frontend = zipWith (convLineToFrontend model [] fallbackTs) [readStart..] msgVals
            tRw1 <- getCurrentTime
            tEnd <- getCurrentTime
            let tt = TranscriptTimings
                  { ttSource        = TSConvOnly
                  , ttEntryCount    = totalLines
                  , ttFileReadMs    = 0
                  , ttParseMs       = 0
                  , ttReconstructMs = 0
                  , ttRewriteMs     = ms tRw0 tRw1
                  , ttEncodeMs      = 0
                  , ttTotalMs       = ms tStart tEnd
                  }
            pure (frontend, tt)
      else do
        tEnd <- getCurrentTime
        let tt = TranscriptTimings
              { ttSource        = TSMissing
              , ttEntryCount    = 0
              , ttFileReadMs    = 0
              , ttParseMs       = 0
              , ttReconstructMs = 0
              , ttRewriteMs     = 0
              , ttEncodeMs      = 0
              , ttTotalMs       = ms tStart tEnd
              }
        pure ([], tt)
  where
    ms a b = round (realToFrac (b `diffUTCTime` a) * 1000 :: Double)

-- | Extract a short snippet of the first user message in a session's
-- transcript, for use as the default session title when the user has not
-- set an explicit description. Reads the indexed transcript format
-- (@conversation.jsonl@) first, falling back to the legacy
-- @transcript.jsonl@. Returns 'Nothing' when the session has no transcript
-- or no user message with text content. The snippet is truncated to 80
-- characters (on a codepoint boundary) to keep the sessions list compact.
firstUserMessageSnippet :: SealPaths -> SessionId -> IO (Maybe Text)
firstUserMessageSnippet paths sid = do
  let legacyPath = sessionTranscriptPath paths sid
      convPath   = sessionConversationPath paths sid
  legacyExists <- doesFileExist legacyPath
  convExists   <- doesFileExist convPath
  if convExists
    then do
      raw <- readFileTextStrict convPath
      let msgs = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                          (filter (not . T.null) (T.lines raw)) :: [Message]
      pure (snippetFromMessages msgs)
    else if legacyExists
      then do
        raw <- readFileTextStrict legacyPath
        let entries = mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
                               (filter (not . T.null) (T.lines raw)) :: [TranscriptEntry]
        pure (snippetFromMessages (legacyRequestMessages entries))
      else pure Nothing

-- | Extract the first user message's text from a list of messages, truncated
-- to 80 characters. Tool-use and tool-result blocks are skipped (only the
-- first 'CbText' block of the first 'User' message is used).
snippetFromMessages :: [Message] -> Maybe Text
snippetFromMessages msgs =
  case filter (\m -> msgRole m == User) msgs of
    (m : _) -> case [t | CbText t <- msgContent m] of
      (t : _) -> Just (truncateSnippet 80 t)
      []      -> Nothing
    [] -> Nothing

-- | Truncate a snippet to at most @n@ characters, appending an ellipsis when
-- truncation occurs. 'T.take' is codepoint-safe for UTF-8 'Text'.
truncateSnippet :: Int -> Text -> Text
truncateSnippet n t
  | T.length t <= n = t
  | otherwise       = T.take n t <> "…"

-- | Extract the request messages from legacy @transcript.jsonl@ entries.
-- Only 'Request'-direction entries carry a payload with a @messages@ array;
-- we collect messages from every request entry (the first user message is
-- always in the first request).
legacyRequestMessages :: [TranscriptEntry] -> [Message]
legacyRequestMessages = concatMap go
  where
    go te
      | teDirection te /= Request = []
      | otherwise = case tePayload te of
          A.Object o -> case KeyMap.lookup (Key.fromText "messages") o of
            Just (A.Array arr) -> mapMaybe decodeMsg (V.toList arr)
            _ -> []
          _ -> []
    decodeMsg v = case A.fromJSON v :: A.Result Message of
      A.Success m -> Just m
      A.Error _   -> Nothing

-- | Map a legacy on-disk transcript line (Haskell TranscriptEntry JSON
-- with @te*@-prefixed fields) to the frontend's TranscriptEntry shape.
teLineToFrontend :: A.Value -> A.Value
teLineToFrontend rawLine =
  let o = case rawLine of
        A.Object m -> m
        _          -> KeyMap.empty
      k = Key.fromText
      lookupT key = case KeyMap.lookup (k key) o of
        Just (A.String t) -> Just t
        _                 -> Nothing
      -- The on-disk `payload` field is a JSON string; decode it to a Value
      -- so we can send it as a JSON object (not a string) in the wire
      -- response. Falls back to the raw string when it's not valid JSON
      -- (defensive against a malformed on-disk line).
      payloadVal = case KeyMap.lookup (k "payload") o of
        Just (A.String s) -> case A.decode (BL.fromStrict (TE.encodeUtf8 s)) of
          Just v  -> v
          Nothing -> A.String s
        other -> fromMaybe A.Null other
      -- The legacy transcript.jsonl entry's `meta` field carries the
      -- channel label (stamped by runTurn's requestMeta). Extract it so
      -- the frontend can attribute user messages to their channel on the
      -- legacy path too. Null when absent (response entries, old entries).
      mChannel = case KeyMap.lookup (k "meta") o of
        Just (A.Object mo) -> case KeyMap.lookup (k "channel") mo of
          Just (A.String ch) -> Just ch
          _                  -> Nothing
        _ -> Nothing
      mUserId = case KeyMap.lookup (k "meta") o of
        Just (A.Object mo) -> case KeyMap.lookup (k "userId") mo of
          Just (A.String u) -> Just u
          _                 -> Nothing
        _ -> Nothing
      mInternal = case KeyMap.lookup (k "meta") o of
        Just (A.Object mo) -> case KeyMap.lookup (k "internal") mo of
          Just (A.Bool b) -> Just b
          _               -> Nothing
        _ -> Nothing
  in object
     [ "id"        .= lookupT "id"
     , "timestamp" .= lookupT "timestamp"
     , "direction" .= lookupT "direction"
     -- No convLen: a legacy transcript.jsonl line carries no trustworthy
     -- position in conversation.jsonl, so these rows offer no branch
     -- button rather than guessing one.
     , "payload"   .= payloadVal
     , "harness"   .= lookupT "correlation"
     , "model"     .= lookupT "model"
     , "channel"   .= mChannel
     , "userId"    .= mUserId
    , "internal"  .= mInternal
     , "raw"       .= TE.decodeUtf8 (BL.toStrict (A.encode rawLine))
     ]

-- | Synthesize frontend TranscriptEntry JSON values for conversation
-- messages that are NOT covered by any 'EntryRecord' (i.e. messages beyond
-- the maximum @convLen@ across all entries). This handles incomplete
-- @entries.jsonl@ files (e.g. due to truncation or a crash during
-- recording) — without this, any conversation messages beyond the last
-- entry's @convLen@ are silently dropped by 'reconstruct', making them
-- invisible in the web UI. Each trailing message is converted via
-- 'convLineToFrontend' (the same function used when @entries.jsonl@ does
-- not exist at all), so User messages become @request@ entries and
-- Assistant messages become @response@ entries with the same shape the
-- frontend's @transcriptToMessages@ expects.
trailingConvEntries
  :: Text     -- ^ model label (for the @model@ field in the frontend entry)
  -> String   -- ^ fallback timestamp (conversation.jsonl carries no timestamps)
  -> Int      -- ^ maxConvLen — the highest @convLen@ across all entry records
  -> [A.Value] -- ^ all conversation.jsonl lines (parsed as Aeson values)
  -> [A.Value] -- ^ frontend TranscriptEntry JSON for the trailing messages
trailingConvEntries model fallbackTs maxConvLen msgVals =
  let convCount = length msgVals
  in if convCount > maxConvLen
       then zipWith (convLineToFrontend model [] fallbackTs)
                    [maxConvLen ..]
                    (drop maxConvLen msgVals)
       else []

-- | Synthesize a frontend TranscriptEntry from a conversation.jsonl line
-- (@role@/@content@). User → request; Assistant → response. The
-- line index (0-based) is used as the entry id — conversation.jsonl
-- carries no per-entry id, and the line index is stable across reads of
-- the same file, so the frontend's dedup-by-id works.
convLineToFrontend :: Text -> [String] -> String -> Int -> A.Value -> A.Value
convLineToFrontend model entryTimestamps fallbackTs idx rawLine =
  let o = case rawLine of
        A.Object m -> m
        _          -> KeyMap.empty
      k = Key.fromText
      role = case KeyMap.lookup (k "role") o of
        Just (A.String t) -> t
        _                  -> "user"
      rawContent = case KeyMap.lookup (k "content") o of
        Just (A.Array arr) -> arr
        _                  -> mempty
      contentBlocks = map cbToFrontend (V.toList rawContent)
      content = A.Array (V.fromList contentBlocks)
      direction :: Text
      direction = if T.toCaseFold role == "user" then "request" else "response"
      -- A conversation line carries its own origin (channel + sender) when it
      -- arrived over an authenticated chat channel. Surface it on the
      -- synthesized entry so a session whose entries.jsonl is missing or torn
      -- still labels each message with who sent it, exactly as the
      -- entries-backed path does from erMeta.
      mOrigin = KeyMap.lookup (k "origin") o
      originField :: Text -> Maybe Text
      originField key = case mOrigin of
        Just (A.Object om) -> case KeyMap.lookup (k key) om of
          Just (A.String t) -> Just t
          _                 -> Nothing
        _ -> Nothing
      payloadJson = if direction == "request"
        then A.object ["messages" A..= [A.object ["role" A..= ("user" :: Text), "content" A..= content]]]
        else A.object ["content" A..= content]
      entryId = T.pack (show idx)
      ts = fromMaybe fallbackTs (lookup idx (zip [0..] entryTimestamps))
    in object
       [ "id"        .= entryId
       , "timestamp" .= T.pack ts
       , "direction" .= direction
       , "payload"   .= payloadJson
       , "harness"   .= (Nothing :: Maybe Text)
       , "model"     .= model
       -- The branch anchor. This path has no entries.jsonl, so the line
       -- index IS the position: after consuming line `idx`, the
       -- conversation is `idx + 1` messages long.
       , "convLen"   .= (idx + 1 :: Int)
       , "channel"   .= originField "channel"
       , "userId"    .= originField "userId"
      , "internal"  .= (Nothing :: Maybe Bool)
      , "raw"       .= TE.decodeUtf8 (BL.toStrict (A.encode rawLine))
      ]

-- | Rewrite one on-disk 'ContentBlock' (GHC-Generics 'TaggedObject' shape)
-- into the Anthropic-style block the frontend parses.
cbToFrontend :: A.Value -> A.Value
cbToFrontend blk =
  let bo = case blk of
        A.Object m -> m
        _          -> KeyMap.empty
      k = Key.fromText
      tag = case KeyMap.lookup (k "tag") bo of
        Just (A.String t) -> Just t
        _                  -> Nothing
      contents = KeyMap.lookup (k "contents") bo
      lookupT key m = case KeyMap.lookup (k key) m of
        Just (A.String t) -> Just t
        _                 -> Nothing
      lookupB key m = case KeyMap.lookup (k key) m of
        Just (A.Bool b) -> Just b
        _               -> Nothing
  in case tag of
       Just "CbText" -> case contents of
         Just (A.String t) -> object ["type" .= ("text" :: Text), "text" .= t]
         _                 -> fallback
       Just "CbThinking" -> case contents of
         Just (A.String t) -> object ["type" .= ("thinking" :: Text), "thinking" .= t]
         _                 -> fallback
       Just "CbToolUse" -> object
         [ "type"  .= ("tool_use" :: Text)
         , "id"    .= fromMaybe "" (lookupT "id" bo)
         , "name"  .= fromMaybe "" (lookupT "name" bo)
         , "input" .= fromMaybe A.Null (KeyMap.lookup (k "input") bo)
         ]
       Just "CbToolResult" -> object
         [ "type"        .= ("tool_result" :: Text)
         , "tool_use_id" .= fromMaybe "" (lookupT "forId" bo)
         , "content"     .= toolResultPartsToFrontend (KeyMap.lookup (k "parts") bo)
         , "is_error"    .= fromMaybe False (lookupB "isError" bo)
         ]
       -- An attachment shows as its kind (@image@ or @file@) with what the
       -- app needs to show or fetch it; never its bytes.
       Just "CbAttachment" -> case KeyMap.lookup (k "attachment") bo of
         Just (A.Object ao) -> object
           [ "type"         .= fromMaybe "file" (lookupT "kind" ao)
           , "attachmentId" .= fromMaybe "" (lookupT "attachmentId" ao)
           , "name"         .= fromMaybe "" (lookupT "name" ao)
           , "mediaType"    .= fromMaybe "" (lookupT "mediaType" ao)
           , "path"         .= fromMaybe "" (lookupT "path" ao)
           , "size"         .= fromMaybe A.Null (KeyMap.lookup (k "size") ao)
           ]
         _ -> fallback
       _ -> fallback
  where
     fallback = object ["type" .= ("text" :: Text), "text" .= TE.decodeUtf8 (BL.toStrict (A.encode blk))]

-- | Rewrite the on-disk 'parts' value into the Anthropic-style array
-- the frontend parses (@[{type:"text", text:"..."}]@). 'ToolResultPart'
-- is a @newtype TrpText Text@, so aeson's derived 'ToJSON' serializes it
-- as a bare JSON string (not a 'TaggedObject'). The on-disk 'parts' is
-- thus @["text"]@, not @[{tag:"TrpText", contents:"text"}]@. Handles both
-- the bare-string shape and the object shape (defensive fallback).
toolResultPartsToFrontend :: Maybe A.Value -> A.Value
toolResultPartsToFrontend mparts =
  case mparts of
    Just (A.Array arr) ->
      A.Array (V.fromList (map trpToFrontend (V.toList arr)))
    other -> fromMaybe A.Null other

trpToFrontend :: A.Value -> A.Value
trpToFrontend blk =
  case blk of
    A.String t -> object ["type" .= ("text" :: Text), "text" .= t]
    A.Object m ->
      let tag = case KeyMap.lookup (Key.fromString "tag") m of
            Just (A.String t) -> Just t
            _                 -> Nothing
          contents = KeyMap.lookup (Key.fromString "contents") m
      in case tag of
           Just "TrpText" -> case contents of
             Just (A.String t) -> object ["type" .= ("text" :: Text), "text" .= t]
             _                 -> object ["type" .= ("text" :: Text), "text" .= TE.decodeUtf8 (BL.toStrict (A.encode blk))]
           _ -> object ["type" .= ("text" :: Text), "text" .= TE.decodeUtf8 (BL.toStrict (A.encode blk))]
    _ -> object ["type" .= ("text" :: Text), "text" .= TE.decodeUtf8 (BL.toStrict (A.encode blk))]

-- | The set of opcode names whose 'EKHarness' entries should surface to
-- the web frontend SPA as distinct harness entries (not be dropped by
-- 'reconEntryToFrontend'). v1: @SKILL_LOAD@ so /skill load invocations
-- appear in the transcript as identifiable skill-load events (per the
-- user's "properly identified as a skill load operation" requirement);
-- @SETUP_REPO@ so the clone/no-op/conflict/failure outcome of a
-- repo-attached session creation is visible in the chat (the frontend's
-- 'transcriptToMessages' renders it as a tool-call box; without this
-- whitelist entry, the SETUP_REPO result recorded by
-- 'recordSetupRepoResult' is dropped before reaching either the WS
-- broadcast or the HTTP seed, so the user sees nothing for the repo
-- setup).
-- @ASK_HUMAN@ so pending questions from channel-originated turns
-- (Telegram, Signal) surface in the web transcript. Without this, a
-- question sent to a chat channel is invisible in the web UI — a
-- "phantom message" that exists in the audit log but not the frontend.
-- Approval-bearing entries always surface regardless of this whitelist.
-- A 'Set' rather than a list to make the shared-state surface
-- discoverable (see the design doc's §8 risk 2).
userSurfacingOps :: Set.Set Text
userSurfacingOps = Set.fromList ["SKILL_LOAD", "SKILL_MANAGE", "SETUP_REPO", "ASK_HUMAN"]

-- | Predicate: does a harness payload's @op.name@ fall in
-- 'userSurfacingOps'? Returns 'False' for payloads with no @op@ key, a
-- non-object @op@, or no @name@ field — those are dropped by the filter
-- (matching the pre-v1 behavior for non-approval harness entries).
-- For @SKILL_MANAGE@, additionally requires @input.action == "load"@
-- (other SKILL_MANAGE actions like write/list/delete are not user-surfacing).
isUserSurfacingOp :: KeyMap.KeyMap Value -> Bool
isUserSurfacingOp o =
  case KeyMap.lookup (Key.fromText "op") o of
    Just (Object opObj) ->
      case KeyMap.lookup (Key.fromText "name") opObj of
        Just (String n)
          | n == "SKILL_MANAGE" -> isSkillLoadAction o
          | otherwise -> n `Set.member` userSurfacingOps
        _               -> False
    _ -> False

-- | Predicate: does a harness payload carry a command note — a @\/model
-- use@ change (@modelChange@) or a @\/stop@ (@stopNote@), as a non-null
-- object?
isCommandNote :: KeyMap.KeyMap Value -> Bool
isCommandNote o = any isObjectAt ["modelChange", "stopNote"]
  where
    isObjectAt key = case KeyMap.lookup (Key.fromText key) o of
      Just (Object _) -> True
      _               -> False

-- | Predicate: does a harness payload's @input.action@ equal @"load"@?
-- Used to distinguish the user-surfacing skill-load action of
-- @SKILL_MANAGE@ from its other actions (write/list/delete).
isSkillLoadAction :: KeyMap.KeyMap Value -> Bool
isSkillLoadAction o =
  case KeyMap.lookup (Key.fromText "input") o of
    Just (Object inputObj) ->
      case KeyMap.lookup (Key.fromText "action") inputObj of
        Just (String a) -> a == "load"
        _               -> False
    _ -> False

-- | Map a reconstructed 'TranscriptEntry' (from 'reconstruct') to the
-- frontend's TranscriptEntry JSON shape.
reconEntryToFrontend :: Int -> TranscriptEntry -> Maybe A.Value
reconEntryToFrontend idx te =
  case tePayload te of
    A.Null -> Nothing
    -- Drop harness entries (opcode invocations from the dispatcher) that
    -- carry a "harness" key in the payload — UNLESS they also carry an
    -- "approval" key (which marks them as approval-evidence entries that
    -- should surface so the user sees the confirmation decision in the
    -- transcript), OR their op.name is in 'userSurfacingOps' (which marks
    -- them as user-surfacing opcode invocations like /skill load that
    -- should appear as distinct harness entries, not be folded into the
    -- surrounding user/assistant bubbles).
    A.Object o
      | KeyMap.member (Key.fromText "harness") o,
        -- GATE 2 of 4: turn-failure entries always surface. They carry no
        -- @op@ key, so 'isUserSurfacingOp' would drop them before the UI
        -- ever sees them. Keyed on @failure@ (the payload field) rather than
        -- @harness@, because gate 3 hardcodes @harness@ to null below.
        not (KeyMap.member (Key.fromText "failure") o),
        not (KeyMap.member (Key.fromText "sessionNotice") o),
        not (KeyMap.member (Key.fromText "approval") o),
        -- A @\/model use@ or @\/stop@ note always surfaces as its own small row.
        not (isCommandNote o),
        not (isUserSurfacingOp o) -> Nothing
    payloadVal -> Just $
      let dirStr = case teDirection te of
            Request  -> "request" :: Text
            Response -> "response"
          payloadJson = rewritePayload False payloadVal (teDirection te)
          -- The `raw` view preserves full tool input_schemas so the
          -- "View raw JSON" modal shows the verbatim schemas the LLM was
          -- sent (the `payload` field strips them to keep the wire small).
          rawJson = rewritePayload True payloadVal (teDirection te)
          entryId = let raw = teId te in if T.null raw then T.pack (show idx) else raw
          -- The originating channel label (e.g. "telegram", "web", "cli"),
          -- stamped into the request entry's erMeta by runTurn's
          -- requestMeta (and into SKILL_LOAD entries by
          -- recordSkillLoadResult). Surfaced as a top-level `channel` field
          -- so the frontend can attribute user messages — and skill loads —
          -- to the channel they came from. Null when the entry carries no
          -- channel (e.g. response entries, CLI TUI turns with no
          -- MessageSource).
          mChannel = case Map.lookup "channel" (teMeta te) of
            Just (A.String ch) -> Just ch
            _                  -> Nothing
          mUserId = case Map.lookup "userId" (teMeta te) of
            Just (A.String u) -> Just u
            _                 -> Nothing
          mInternal = case Map.lookup "internal" (teMeta te) of
            Just (A.Bool b) -> Just b
            _               -> Nothing
          -- The model call a response came from, and its turn: the same
          -- ids the live stream's frames carried, so a client replaces
          -- its preview with this entry; and how a response ended.
          -- Absent on older entries.
          metaText key = case Map.lookup key (teMeta te) of
            Just (A.String t) -> Just t
            _                 -> Nothing
      in object
         [ "id"        .= entryId
         , "timestamp" .= T.pack (showIso (teTimestamp te))
         , "direction" .= dirStr
         -- `payload` is a JSON OBJECT (not a string) so the frontend can
         -- access its fields directly without a second JSON.parse pass.
         -- The old format encoded payload as a JSON string
         -- (TE.decodeUtf8 (A.encode payloadJson)), which forced the browser
         -- to parse the outer JSON (un-escaping every `\"` in the payload
         -- string), then call JSON.parse(payload) AGAIN to parse the inner
         -- JSON — two full parse passes with O(n) escape processing in
         -- between. For a 279KB body this took ~889ms; as an object it's a
         -- single pass and should be <10ms.
         , "payload"   .= payloadJson
         , "harness"   .= (Nothing :: Maybe Text)
         -- The model that generated this entry's messages, stamped by
         -- 'Seal.Transcript.Reconstruct.toEntry' from the effective
         -- envelope at that turn. The web frontend labels each LLM
         -- message with it, so the transcript view attributes a reply to
         -- the model that produced it instead of showing a constant
         -- "Assistant". Null for entries that have no model (non-LLM
         -- events, and legacy lines that never recorded one).
         , "model"     .= teModel te
         -- The branch anchor: the conversation length AFTER this entry.
         -- The web frontend needs a position in conversation.jsonl to
         -- branch from; its row `id` is only a render index. Null when
         -- the entry has no trustworthy position (legacy lines).
         , "convLen"   .= teConvLen te
         , "channel"   .= mChannel
         , "userId"    .= mUserId
        , "internal"  .= mInternal
         , "responseId" .= metaText "responseId"
         , "turnId"    .= metaText "turnId"
         , "outcome"   .= metaText "outcome"
         -- The `raw` field carries the full rewritten payload with tool
         -- input_schemas preserved, so the frontend's "View raw JSON"
         -- modal shows the verbatim schemas the LLM was sent. The legacy
         -- path (teLineToFrontend) still ships the verbatim on-disk line.
         , "raw"       .= TE.decodeUtf8 (BL.toStrict (A.encode rawJson))
         ]

-- | 'reconEntryToFrontend' over a whole list, folding the machine each
-- untrusted call ran on onto the REQUEST entry that follows it (issue #477).
--
-- The gateway records the machine on an EKHarness entry (see
-- 'Seal.Transcript.Reconstruct.harnessPayload'), but those entries are dropped
-- before the browser sees them unless they are user-surfacing. The machine is
-- therefore attached to the request entry that carries the tool_results, keyed
-- by the tool-call id — so the frontend can pair each with the tool_use block
-- that asked for it, regardless of transcript order.
--
-- The map is CLEARED after each attach: tool-call ids are synthesised per
-- response ('call_xml_N') and repeat across turns, so a stale entry would
-- name the wrong machine for a later call.
reconEntriesToFrontend :: Int -> [TranscriptEntry] -> [A.Value]
reconEntriesToFrontend startIdx tes = go Map.empty (zip [startIdx ..] tes)
  where
    go _ [] = []
    go pending ((idx, te) : rest) =
      let pending1 = case machineOfHarness te of
            Just (cid, name, ran) ->
              Map.insert cid (A.object [ "name" .= name, "ran" .= ran ]) pending
            Nothing -> pending
      in case reconEntryToFrontend idx te of
           Nothing -> go pending1 rest
           Just v
             -- A harness invocation CONTRIBUTES but never RECEIVES: a
             -- user-surfacing harness row (SETUP_REPO, SKILL_LOAD) is itself a
             -- Request entry, and must not be handed a machine map meant for
             -- the transcript entry that follows it.
             | isHarnessPayload te -> v : go pending1 rest
             -- The machine rides on the request entry that carries the
             -- tool_results, and the map is then CLEARED: tool-call ids are
             -- synthesised per response and repeat across turns.
             | teDirection te == Request,
               let mine = Map.filterWithKey (\cid _ -> cid `Set.member` resultIds te) pending1,
               not (Map.null mine) ->
                 withMachines mine v : go Map.empty rest
             -- A request that answers none of the pending calls (a turn cut
             -- short after its response: Loop writes no following request)
             -- still clears them, so a machine can never ride onto a later
             -- turn's request that happens to reuse a call id.
             | teDirection te == Request, not (Map.null pending1) ->
                 v : go Map.empty rest
             | otherwise -> v : go pending1 rest

    isHarnessPayload te = case tePayload te of
      A.Object o -> KeyMap.member (Key.fromText "harness") o
      _          -> False

    -- The tool_use ids this request entry carries a tool_result for. The
    -- machines map is filtered to these, so a pending entry can only ride on
    -- the request that actually answers it.
    --
    -- NOTE the shape: @tePayload@ is the ON-DISK encoding (aeson's generic
    -- tagged form, @{"tag":"CbToolResult","forId":"c1"}@). The anthropic
    -- @tool_result@/@tool_use_id@ shape is produced later, inside
    -- 'reconEntryToFrontend' by 'cbToFrontend', so it must not be matched here.
    resultIds te = case tePayload te of
      A.Object o ->
        case KeyMap.lookup (Key.fromText "messages") o of
          Just (A.Array msgs) -> Set.fromList (concatMap blockIds (V.toList msgs))
          _                   -> Set.empty
      _ -> Set.empty

    blockIds (A.Object m) =
      case KeyMap.lookup (Key.fromText "content") m of
        Just (A.Array bs) -> concatMap resultId (V.toList bs)
        _                 -> []
    blockIds _ = []

    resultId (A.Object b)
      | KeyMap.lookup (Key.fromText "tag") b == Just (A.String "CbToolResult"),
        Just (A.String i) <- KeyMap.lookup (Key.fromText "forId") b = [i]
    resultId _ = []

    withMachines m v = case v of
      A.Object o ->
        let km = KeyMap.fromList [ (Key.fromText cid, fate) | (cid, fate) <- Map.toList m ]
        in A.Object (KeyMap.insert (Key.fromText "machines") (A.Object km) o)
      other -> other

-- | The machine a harness entry records, if it carries a call id and a
-- machine name. @ran@ is False when the dispatcher recorded a resolution
-- failure (meta.error == "machine"), in which case the name is the one the
-- model ASKED for rather than one it ran on.
machineOfHarness :: TranscriptEntry -> Maybe (Text, Text, Bool)
machineOfHarness te =
  case tePayload te of
    A.Object o
      | KeyMap.member (Key.fromText "harness") o,
        Just (A.String cid) <- KeyMap.lookup (Key.fromText "callId") o,
        Just (A.String nm)  <- KeyMap.lookup (Key.fromText "machine") o ->
          -- @error@ is written into erMeta by the dispatcher and reaches us
          -- as teMeta; harnessPayload does not project it into the payload.
          let ran = case Map.lookup "error" (teMeta te) of
                      Just (A.String "machine") -> False
                      _                         -> True
          in Just (cid, nm, ran)
    _ -> Nothing

-- | Rewrite a reconstructed payload 'Value' from GHC-Generics
-- 'TaggedObject' encoding to the Anthropic-style JSON the frontend parses.
-- When @preserveSchemas@ is 'True', the @tools@ array keeps its full
-- @input_schema@/parameters fields — used to build the @raw@ view so the
-- "View raw JSON" modal shows the verbatim schemas the LLM was sent. When
-- 'False', 'toolsWithDescriptions' strips them to keep the wire payload
-- small (the frontend's collapsed Tools row only needs names + descriptions).
rewritePayload :: Bool -> A.Value -> Direction -> A.Value
rewritePayload preserveSchemas val dir =
  case val of
    A.Object o ->
      let k = Key.fromText
          rewriteMsgs = case KeyMap.lookup (k "messages") o of
            Just (A.Array arr) ->
              let msgs = map rewriteMessage (V.toList arr)
              in ["messages" .= A.Array (V.fromList msgs)]
            _ -> []
          rewriteContent = case KeyMap.lookup (k "content") o of
            Just (A.Array arr) ->
              let blocks = map cbToFrontend (V.toList arr)
              in ["content" .= A.Array (V.fromList blocks)]
            _ -> []
          passthrough key = case KeyMap.lookup key o of
            Just v  -> [key .= v]
            Nothing -> []
          usageFields = case KeyMap.lookup (k "usage") o of
            Just (A.Object uo) ->
              let uIn  = case KeyMap.lookup (k "input")  uo of
                    Just n -> Just n; _ -> Nothing
                  uOut = case KeyMap.lookup (k "output") uo of
                    Just n -> Just n; _ -> Nothing
              in case (uIn, uOut) of
                   (Just _, Just _) ->
                     [ "usage" .= object
                       [ "input_tokens"  .= uIn
                       , "output_tokens" .= uOut
                       ]
                     ]
                   _ -> []
            _ -> []
          toolsField = if preserveSchemas
            then passthrough (k "tools")
            else toolsWithDescriptions o
          fields = case dir of
            Request ->
              passthrough (k "system")
               <> passthrough (k "model")
               -- Replace the full tool definitions with name + description,
               -- stripping input_schema/parameters to keep the wire payload
               -- small. The full definitions (with input_schema) are the
               -- same across every request turn and can be 11KB+ each;
               -- shipping them in all 73 request entries of a 146-turn
               -- session wastes ~840KB. The frontend's "Tools" collapsed
               -- row shows the names + descriptions, and the expanded
               -- view's JSON carries the name + description array (useful
               -- for seeing WHAT tools were available + what they do, just
               -- not the full schemas). The frontend already deduplicates
               -- tools via `seenTools` so only the first occurrence renders.
               -- The @raw@ view (built with preserveSchemas=True) ships the
               -- full tools array so the "View raw JSON" modal shows the
               -- verbatim schemas the LLM was sent.
               <> toolsField
               <> passthrough (k "toolChoice")
               <> passthrough (k "maxTokens")
               <> passthrough (k "approval")
               <> passthrough (k "compaction")
               -- GATE 4 of 4: pass the failure payload through. Without
               -- this the entry survives the filter and arrives with an
               -- empty payload -- the row renders, but blank.
               <> passthrough (k "failure")
               <> passthrough (k "sessionNotice")
               <> passthrough (k "modelChange")
               <> passthrough (k "stopNote")
               <> passthrough (k "op")
               -- Harness/opcode-invocation entries (EKHarness) carry the
               -- opcode's input + result under these keys (see
               -- Seal.Transcript.Reconstruct.harnessPayload). The SKILL_LOAD
               -- result entry is a Request-direction harness entry; without
               -- passing @input@ + @result@ through, the frontend's
               -- @transcriptToMessages@ sees @op.name = "SKILL_LOAD"@ but no
               -- @result@, so the skill-load tool-call box never renders.
                <> passthrough (k "input")
                <> passthrough (k "result")
                <> passthrough (k "channel")
                <> rewriteMsgs
            Response ->
              passthrough (k "model")
               <> rewriteContent
               <> usageFields
               <> passthrough (k "stop")
               <> passthrough (k "durationMs")
      in A.object fields
    _ -> val

-- | Extract name + description from a tools array, dropping input_schema /
-- parameters to keep the wire payload small. Returns
-- @["tools" .= [...]]@ where each element is
-- @{"name": "<toolName>", "description": "<toolDesc>"}@ — the shape the
-- frontend's 'extractToolDefNames' parses. Returns @[]@ when the tools field
-- is absent or not an array.
toolsWithDescriptions :: KeyMap.KeyMap Value -> [(Key, Value)]
toolsWithDescriptions o =
  case KeyMap.lookup (Key.fromText "tools") o of
    Just (A.Array arr) ->
      let defs = map toolNameDesc (V.toList arr)
      in ["tools" .= A.Array (V.fromList defs)]
    _ -> []
  where
    -- Extract {name, description} from a tool definition Value, dropping
    -- input_schema / parameters. Handles both the Anthropic shape
    -- ({name, description, input_schema}) and the Ollama shape
    -- ({type:"function", function:{name, description, parameters}}).
    toolNameDesc v = case v of
      A.Object td ->
        case ( KeyMap.lookup (Key.fromText "name") td
             , KeyMap.lookup (Key.fromText "description") td ) of
          (Just n, Just d) -> A.object ["name" .= n, "description" .= d]
          (Just n, Nothing) -> A.object ["name" .= n]
          (Nothing, _) -> case KeyMap.lookup (Key.fromText "function") td of
            Just (A.Object fn) -> case KeyMap.lookup (Key.fromText "name") fn of
              Just n -> case KeyMap.lookup (Key.fromText "description") fn of
                Just d -> A.object ["name" .= n, "description" .= d]
                Nothing -> A.object ["name" .= n]
              Nothing -> A.object ["name" .= A.Null]
            _ -> A.object ["name" .= A.Null]
      _ -> A.object ["name" .= A.Null]

-- | Rewrite one 'Message' (@{role, content: [...]}@, strip-prefix camelCase
-- JSON) to the Anthropic-style shape (@{role, content: [...]}@) the frontend
-- parses, with content blocks rewritten by 'cbToFrontend'. The role is
-- lowercased because GHC-Generics encodes 'User'/'Assistant' as
-- @"User"@/@"Assistant"@ but the frontend checks @msg.role === "user"@.
rewriteMessage :: A.Value -> A.Value
rewriteMessage msg =
  case msg of
    A.Object mo ->
      let k = Key.fromText
          role = case KeyMap.lookup (k "role") mo of
            Just (A.String t) -> T.toLower t
            _                 -> "user" :: Text
          rawContent = case KeyMap.lookup (k "content") mo of
            Just (A.Array arr) -> arr
            _                  -> mempty
          blocks = map cbToFrontend (V.toList rawContent)
      in A.object
         [ "role"    .= role
         , "content" .= A.Array (V.fromList blocks)
         ]
    _ -> msg

-- | ISO-8601 with milliseconds + Z (the frontend's expected timestamp shape).
showIso :: UTCTime -> String
showIso = formatTime defaultTimeLocale "%Y-%m-%dT%H:%M:%S%3QZ"

-- | The ISO timestamp of the most recent @request@-direction entry in a
-- session's transcript (the last time the USER sent a message), or 'Nothing'
-- ── Fast variants for buildListsSnapshot ───────────────────────────────
--
-- These functions avoid the full transcript read + parse + reconstruction
-- that 'firstUserMessageSnippet' performs. They are
-- used by 'buildListsSnapshot' which calls them for EVERY session (704+
-- sessions × 2.7MB avg transcript = ~2GB of I/O on every call with the
-- slow versions). 'firstUserMessageSnippetFast' goes further: it streams
-- the file line-by-line via conduit and stops as soon as the first user
-- message is found, avoiding reading the entire file.

-- | Fast variant of 'firstUserMessageSnippet': streams the conversation
-- file line-by-line and stops after the first user message, instead of
-- parsing the entire file. For 'conversation.jsonl' (the common case), each
-- line is a JSON 'Message'; we decode lines one at a time and return the
-- first @User@ message's text (truncated to 80 chars). For legacy
-- 'transcript.jsonl', each line is a 'TranscriptEntry'; we extract request
-- messages and return the first user text. Returns 'Nothing' when no
-- transcript file exists or no user message is found.
firstUserMessageSnippetFast :: SealPaths -> SessionId -> IO (Maybe Text)
firstUserMessageSnippetFast paths sid = do
  let legacyPath = sessionTranscriptPath paths sid
      convPath   = sessionConversationPath paths sid
  convExists <- doesFileExist convPath
  if convExists
    then streamFirstMatch matchFirstUserMsg convPath
    else do
      legacyExists <- doesFileExist legacyPath
      if legacyExists
        then streamFirstMatch matchFirstLegacyUserMsg legacyPath
        else pure Nothing
  where
    matchFirstUserMsg bs =
      case A.decodeStrict bs :: Maybe Message of
        Just m | msgRole m == User -> snippetFromMessages [m]
        _ -> Nothing
    matchFirstLegacyUserMsg bs =
      case A.decodeStrict bs :: Maybe TranscriptEntry of
        Just te | teDirection te == Request ->
          case legacyRequestMessages [te] of
            (m : _) | msgRole m == User -> snippetFromMessages [m]
            _ -> Nothing
        _ -> Nothing

-- | The per-session facts derived from @entries.jsonl@ in ONE parse. Kept as
-- one type so adding a fact never costs another read of the file (see
-- 'sessionEntryFactsFast').
data SessionEntryFacts = SessionEntryFacts
  { sefLastUserMessageAt :: Maybe Text
    -- ^ Timestamp of the last 'EKRequest' (sidebar sort order).
  , sefTokensUsed        :: Maybe Int
    -- ^ Context occupancy of the most recent completed response:
    -- @input + output@ of the last 'EKResponse' that reported non-zero usage.
    -- 'Nothing' when no response ever reported usage.
  , sefLastEntryAt       :: Maybe UTCTime
    -- ^ Time of the newest entry of any kind: when the session last did
    -- something.
  , sefNewestEntry       :: Maybe (Text, UTCTime)
    -- ^ The newest message entry, by the id the transcript gives it and its
    -- time: a request, a response or a turn failure. Tool steps don't count,
    -- since most of them are not shown.
  , sefTokensTotal       :: Maybe Int
    -- ^ The session's total: @input + output@ summed over every response
    -- that reported usage. 'Nothing' when none did.
  , sefToolCalls         :: Maybe ToolTally
    -- ^ The session's tool calls: every entry's recorded tally summed, over
    -- the whole session. 'Nothing' when no entry carries one (a session from
    -- before the tally existed, or one that has run no tool).
  } deriving stock (Eq, Show)

-- | Read the session's @entries.jsonl@ ONCE and derive both per-session facts.
--
-- This file is payload-free by design (avg ~128KB, vs 2.7MB for
-- @conversation.jsonl@) and its 'EntryRecord.erUsage' carries the provider's
-- reported token counts for each response. Deriving the token count here — from
-- the whole session rather than from whatever chunk window a client happens to
-- have loaded — is what makes the status-bar count independent of scrolling.
--
-- 'Nothing' fields when @entries.jsonl@ is absent (a brand-new session, or a
-- legacy @transcript.jsonl@-only one).
sessionEntryFactsFast :: SealPaths -> SessionId -> IO SessionEntryFacts
sessionEntryFactsFast paths sid = do
  let entriesPath = sessionEntriesPath paths sid
  entriesExist <- doesFileExist entriesPath
  if not entriesExist
    then pure (SessionEntryFacts Nothing Nothing Nothing Nothing Nothing Nothing)
    else do
      raw <- readFileTextStrict entriesPath
      let es = parseEntryRecordsLazy raw
      pure SessionEntryFacts
        { sefLastUserMessageAt = lastRequestTs es
        , sefTokensUsed        = lastNonZeroUsageTokens es
        , sefLastEntryAt       = erTimestamp <$> listToMaybe (reverse es)
        , sefNewestEntry       = newestMessageEntry es
        , sefTokensTotal       = totalUsageTokens es
        , sefToolCalls         = sessionToolCalls es
        }

-- | The session's tool-call tally: every entry's recorded tally summed.
-- 'Nothing' when no entry carries one. A malformed value on one entry simply
-- contributes nothing (see 'tallyFromMeta'), so one damaged line cannot fail
-- the whole session listing.
sessionToolCalls :: [EntryRecord] -> Maybe ToolTally
sessionToolCalls es =
  sumTallies [ t | e <- es, Just t <- [tallyFromMeta (erMeta e)] ]

-- | @input + output@ summed over every response that reported usage;
-- 'Nothing' when the sum is zero (no response reported a measurement).
totalUsageTokens :: [EntryRecord] -> Maybe Int
totalUsageTokens es =
  let total = sum [ uIn + uOut | e <- es, erKind e == EKResponse, Just (Usage uIn uOut) <- [erUsage e] ]
  in if total > 0 then Just total else Nothing

-- | The id and time of the newest request, response or turn-failure entry.
-- An entry with an empty id is named by its position, as
-- 'reconEntryToFrontend' names it.
newestMessageEntry :: [EntryRecord] -> Maybe (Text, UTCTime)
newestMessageEntry es =
  listToMaybe
    [ (if T.null (erId e) then T.pack (show i) else erId e, erTimestamp e)
    | (i, e) <- reverse (zip [0 :: Int ..] es)
    , isMessage e
    ]
  where
    isMessage e = case erKind e of
      EKRequest -> True
      EKResponse -> True
      EKHarness -> Map.member "failure" (erMeta e)
      EKCompaction -> False

-- | Walk the entry list and return @input + output@ for the most recent
-- 'EKResponse' whose usage was non-zero.
--
-- Zero usage is NOT a measurement: the local Ollama path emits @Usage 0 0@ when
-- a stream ends without a usage frame ('Seal.Providers.Ollama'), so a zero must
-- fall through to the previous real measurement rather than reporting that the
-- session's context is empty.
lastNonZeroUsageTokens :: [EntryRecord] -> Maybe Int
lastNonZeroUsageTokens = go Nothing
  where
    go acc [] = acc
    go acc (e : es) = case erKind e of
      EKResponse -> case erUsage e of
        Just (Usage uIn uOut)
          | uIn + uOut > 0 -> go (Just (uIn + uOut)) es
        _ -> go acc es
      _ -> go acc es

-- ── internals ──────────────────────────────────────────────────────────

-- | Lazily parse non-empty lines as 'EntryRecord' values.
parseEntryRecordsLazy :: Text -> [EntryRecord]
parseEntryRecordsLazy raw =
  mapMaybe (A.decode . BL.fromStrict . TE.encodeUtf8)
           (filter (not . T.null) (T.lines raw))

-- | Find the timestamp of the last 'EKRequest' entry, formatted as ISO.
lastRequestTs :: [EntryRecord] -> Maybe Text
lastRequestTs = go Nothing
  where
    go acc [] = fmap (T.pack . showIso) acc
    go acc (e : es) = case erKind e of
      EKRequest -> go (Just (erTimestamp e)) es
      _         -> go acc es
