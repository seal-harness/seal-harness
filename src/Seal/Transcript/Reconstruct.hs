{-# LANGUAGE OverloadedStrings #-}
-- | Pure reconstruction from the new indexed transcript format
-- (@conversation.jsonl@ + @entries.jsonl@) back to the old
-- 'TranscriptEntry' stream. The reconstructed entries are byte-identical to
-- what the old @transcript.jsonl@ format would have stored, modulo the
-- intentional uncapping improvement (the new format stores full messages
-- where the old format may have size-capped payloads).
--
-- A 'Request' entry @i@ is reconstructed with:
--
-- * @messages = conversation[0 .. convLen_i)@ (the prefix of conversation lines
--   in effect at that turn);
-- * the left-folded effective envelope at @i@ (model / system / tools /
--   toolChoice / maxTokens), wrapped into a 'CompletionRequest'-shaped
--   'Value';
-- * @teModel@ = the effective envelope's model at @i@ (the model that
--   generated the entry's messages — the web transcript view labels each
--   LLM message with it);
-- * the same direction + meta as the stored entry.
--
-- A 'Response' entry is reconstructed by re-inserting the assistant content
-- blocks from @conversation.jsonl@ (the lines between the prior request's
-- @convLen@ and this response's @convLen@) into the stored response envelope.
--
-- 'EKHarness' and 'EKCompaction' events carry no envelope; they round-trip
-- their metadata + a 'Request'/'Response' direction derived from their kind
-- (a harness turn is a 'Request' from the user side; a compaction is a
-- boundary marker with 'Request' direction).
module Seal.Transcript.Reconstruct
  ( reconstruct
  , reconstructStreaming
  , reconstructStreamingPage
  ) where

import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Map.Strict qualified as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Core.Types (ModelId (..))
import Seal.Providers.Class (Message (..), ToolChoice (..), ToolDefinition (..))
import Seal.Transcript.ConvIndex
  ( ConvIndexHandles, readConvLinesWith, withConvIndex
  , convLineCount )
import Seal.Transcript.Entries
import Seal.Transcript.Types (Direction (..), TranscriptEntry (..))

-- | Maximum conversation lines to read per entry when reconstructing.
-- Entries whose delta (erConvLen - priorConvLen) exceeds this are
-- truncated to the last N messages — the most recent ones, which are
-- what the frontend displays. This bounds total memory to
-- pageEntries × maxLinesPerEntry × avgLineSize regardless of the
-- conversation's total size or entry distribution. Without this cap, a
-- session where the last 49 entries span 709K of 724K conversation lines
-- would load ~3.6GB into memory, causing OOM.
maxLinesPerEntry :: Int
maxLinesPerEntry = 100

-- | Cap the read range to the last 'maxLinesPerEntry' lines.
capStart :: Int -> Int -> Int
capStart start end = max start (end - maxLinesPerEntry)

-- | Reconstruct the old 'TranscriptEntry' stream from the two new files.
--
-- The input is the full conversation (the @conversation.jsonl@ contents decoded
-- into a @[Message]@) and the full entry stream (the @entries.jsonl@ contents
-- decoded into an @[EntryRecord]@). The output is one 'TranscriptEntry' per
-- 'EntryRecord', in order, with payloads rebuilt from the conversation prefix
-- and the effective envelope.
--
-- The first request's envelope is the initial envelope passed in (there is no
-- prior to delta against, so the first request's full envelope is the
-- baseline). Subsequent requests fold deltas on top.
--
-- Both 'EKRequest' and 'EKResponse' entries carry ONLY the NEW messages added
-- since the prior turn (@conv[start:end]@), NOT the cumulative conversation
-- prefix. This is the whole point of the indexed transcript delta format: the on-disk
-- @conversation.jsonl@ already stores each message exactly once, and
-- re-embedding the full history into every request entry would be O(N²) in
-- the conversation length (a 146-turn session would ship ~5,000 redundant
-- message copies, turning 280KB on disk into ~18MB on the wire). The frontend
-- extracts only the last message of each request for display, so the chat
-- view is unaffected; the "View raw JSON" modal shows the delta payload (the
-- new messages + the effective envelope), which is what the user actually
-- wants to inspect when debugging a single turn.
reconstruct :: [Message] -> [EntryRecord] -> [TranscriptEntry]
reconstruct conv = go 0 Nothing
  where
    -- @start@ is the conversation-line index where the current turn's new
    -- messages begin (i.e. the prior response's convLen, or 0 for the first
    -- turn). @mEnv@ is the effective envelope at the most recent request (used
    -- to reconstruct response payloads, which carry the request's model).
    go :: Int -> Maybe Envelope -> [EntryRecord] -> [TranscriptEntry]
    go _ _       [] = []
    go start mEnv (e : es) =
      case erKind e of
        EKRequest ->
          let env = effectiveAtE e mEnv
              end = erConvLen e
              -- Delta-only: the NEW messages added since the prior turn
              -- (conv[start:end]), NOT the cumulative prefix.
              msgs = take (end - start) (drop start conv)
              -- Only include envelope fields when they CHANGED from the
              -- prior effective envelope. The frontend deduplicates System
              -- Prompt and Tools rows independently, so shipping the same
              -- 36KB system prompt + 14KB tools array in all 73 request
              -- entries of a 146-turn session wastes ~3.6MB. Omitting
              -- unchanged fields lets the frontend skip the rows for those
              -- entries (it only renders the first occurrence of each
              -- unique system prompt / tools pair).
              sys = if envSystem env /= (envSystem =<< mEnv)
                      then envSystem env
                      else Nothing
              tools = if envTools env /= maybe [] envTools mEnv
                        then Just (envTools env)
                        else Nothing
              payload = requestPayload env sys tools msgs
              entry = toEntry end e Request (modelOf env) payload
          in entry : go end (Just env) es
        EKResponse ->
          let end = erConvLen e
              msgs = take (end - start) (drop start conv)
              payload = responsePayload mEnv msgs e
              entry = toEntry end e Response (mEnv >>= modelOf) payload
          in entry : go end mEnv es
        EKHarness ->
          -- A harness entry's erConvLen is a DELTA: the number of
          -- conversation lines IT contributed (0 for a plain opcode
          -- invocation; 1 for a skill-load or setup-repo result, which
          -- append a message). The writer records it that way
          -- (Handles/Transcript.hs:360-366), so slice @erConvLen@ lines
          -- starting at @start@ and advance by that much.
          --
          -- Advancing by 0 for a plain invocation leaves the cursor put, so
          -- the next response slices from the same @start@ — resetting it
          -- would make that response return the whole conversation.
          let delta = erConvLen e
              end = start + delta
              payload = harnessPayload (take delta (drop start conv)) e
              entry = toEntry end e Request Nothing payload
          in entry : go end mEnv es
        EKCompaction ->
          let end = erConvLen e
              entry = toEntry end e Request Nothing (compactionPayload e)
          in entry : go end mEnv es

-- | The effective envelope at a request entry. The first request has no
-- prior envelope, so its delta is folded against a default baseline; in
-- practice the writer always emits a full envelope on the first request,
-- so the delta carries every field. We fall back to a sensible default
-- only if the delta is absent (a malformed entry).
effectiveAtE :: EntryRecord -> Maybe Envelope -> Envelope
effectiveAtE e mEnv =
  let baseline = fromMaybe defaultEnv mEnv
  in case erEnvelope e of
       Nothing -> baseline
       Just d  -> applyDelta baseline d

-- | A neutral baseline envelope used when no prior envelope exists.
defaultEnv :: Envelope
defaultEnv = Envelope (ModelId "") Nothing [] ToolAuto 0

-- | The model to attribute to an entry: the envelope's model, or 'Nothing'
-- when the envelope carries no model.
--
-- A request written without an envelope delta reconstructs against
-- 'defaultEnv', whose model is the empty string. The frontend uses this
-- value as the message label, so an empty label must never be emitted —
-- 'Nothing' lets the frontend fall back to its own label instead.
modelOf :: Envelope -> Maybe ModelId
modelOf env = case envModel env of
  m@(ModelId t)
    | not (T.null t) -> Just m
    | otherwise      -> Nothing

-- | Build the old 'Request' payload: a 'CompletionRequest'-shaped JSON object
-- carrying the model, system, tools, toolChoice, maxTokens, and the message
-- prefix in effect at this turn. The @sys@ and @tools@ arguments are the
-- system prompt and tools to include — 'Nothing' means "omit the field"
-- (used when the value is unchanged from the prior request, so the frontend
-- skips the redundant row). Mirrors the old 'ToJSON CompletionRequest'
-- encoding so a "view raw" reproduces the bytes the old format stored.
--
-- Messages are encoded exactly as stored. A user message that arrived over a
-- chat channel carries its structured @origin@ (channel + sender id) here, but
-- NOT the @[channel:userId]@ tag the model read: that tag is a rendering
-- applied when the request is built
-- ('Seal.Transcript.Origin.annotateOrigins'), and the bytes actually sent live
-- in @requests.jsonl@. Keeping the tag out of the reconstructed payload keeps
-- the user's own words intact in the transcript view and in search.
requestPayload :: Envelope -> Maybe Text -> Maybe [ToolDefinition] -> [Message] -> Value
requestPayload env sys mTools msgs = object $
  [ "model"      .= envModel env
  , "messages"   .= msgs
  ] <> toolsField
    <> [ "toolChoice" .= envToolChoice env
       , "maxTokens"  .= envMaxTokens env
       ] <> systemField
  where
    systemField = case sys of
      Nothing -> []  -- unchanged from prior; omit so frontend skips
      Just s  -> ["system" .= s]
    toolsField = case mTools of
      Nothing -> []  -- unchanged from prior; omit so frontend skips
      Just ts -> ["tools" .= ts]

-- | Build the old 'Response' payload: the assistant content blocks (drawn
-- from the conversation lines added since the prior turn) plus the usage /
-- stop / duration metadata stored on the entry.
responsePayload :: Maybe Envelope -> [Message] -> EntryRecord -> Value
responsePayload mEnv msgs e = object
  [ "model"    .= (envModel <$> mEnv)
  , "content"  .= concatMap msgContent msgs
  , "usage"    .= erUsage e
  , "stop"     .= erStop e
  , "durationMs" .= erDurationMs e
  ]

-- | A compaction entry's payload: the rendered checkpoint summary, how many
-- messages this checkpoint folded, and the conversation index where the
-- verbatim tail starts. An entry with no valid @checkpoint.*@ metadata (an
-- older build's entry) stays @Null@.
compactionPayload :: EntryRecord -> Value
compactionPayload e =
  case (summary, folded, keptFrom) of
    (Just s, Just f, Just k) ->
      object ["compaction" .= object
        [ "summary" .= s, "folded" .= f, "keptFrom" .= k ]]
    _ -> Null
  where
    summary = case Map.lookup "checkpoint.summary" (erMeta e) of
      Just (String t) | not (T.null (T.strip t)) -> Just t
      _ -> Nothing
    folded = readInt "checkpoint.folded"
    keptFrom = readInt "checkpoint.keptFrom"
    readInt key = case Map.lookup key (erMeta e) of
      Just v -> case A.fromJSON v of
        A.Success n -> Just (n :: Int)
        A.Error _ -> Nothing
      Nothing -> Nothing

-- | A harness turn's payload: the conversation lines added since the prior
-- turn (the harness's input/output as messages), plus the harness name and
-- the opcode metadata. The @op@ field is always included in the base
-- payload (v1: so the frontend filter 'Seal.Gateway.Transcript.reconEntryToFrontend'
-- can whitelist @op.name == "SKILL_LOAD"@ and surface /skill load
-- invocations as distinct harness entries). The @input@, @result@, and
-- @channel@ fields are included when present in @erMeta@ (the 'SKILL_LOAD'
-- result entry recorded by 'Seal.ISA.Dispatch.recordSkillLoadResult' carries
-- input + result + the originating channel label, so the frontend can render
-- the skill body in a collapsible tool-call box AND surface channel
-- provenance in the source label). When the entry carries approval metadata
-- (erMeta has an "approval" key), the payload also includes the approval
-- info so the frontend can render the confirmation decision.
harnessPayload :: [Message] -> EntryRecord -> Value
harnessPayload msgs e =
  -- Only EMIT the key when a failure entry actually carries one. Writing
  -- @"failure" .= Nothing@ would still put @"failure": null@ on the wire,
  -- and the gateway filter (Gateway/Transcript.hs) keys on the key's
  -- PRESENCE -- so every harness entry would have looked like a failure and
  -- surfaced in the transcript. (Caught by ApiSpec's per-entry-timestamps
  -- test, which asserts a MEMORY_READ harness entry is filtered out.)
  let base = object
        [ "messages" .= msgs
        , "harness"  .= erHarness e
        , "op"       .= (Map.lookup "op" (erMeta e) :: Maybe Value)
        , "input"    .= (Map.lookup "input" (erMeta e) :: Maybe Value)
        , "result"   .= (Map.lookup "result" (erMeta e) :: Maybe Value)
        , "channel"  .= (Map.lookup "channel" (erMeta e) :: Maybe Value)
        -- A @\/model use@ note: the provider and model the session now uses.
        , "modelChange" .= (Map.lookup "modelChange" (erMeta e) :: Maybe Value)
        -- A @\/stop@ note: what the stop cancelled.
        , "stopNote" .= (Map.lookup "stopNote" (erMeta e) :: Maybe Value)
        -- GATE 1 of 4 for turn-failure entries (design §3.2). Without this
        -- projection the entry reaches the frontend with no data and renders
        -- nothing -- the filter alone would let it through and still show a
        -- blank row. @failure@ is a distinct key, not an overload of
        -- @harness@: 'Seal.Gateway.Transcript.reconEntryToFrontend' hardcodes
        -- @harness@ to null, and the frontend uses @harness@ as an
        -- agent-label fallback.
        ]
      -- Attach @failure@ ONLY when erMeta carries one. Writing
      -- @"failure" .= Nothing@ would emit @"failure": null@, and the
      -- gateway filter keys on the key's PRESENCE -- so every harness entry
      -- would have looked like a failure. (Caught by ApiSpec's
      -- per-entry-timestamps test, which asserts a MEMORY_READ harness entry
      -- is filtered out.)
      withFailure = attachMeta "failure" base
      -- Issue #477: the machine and the tool-call id, each attached ONLY when
      -- erMeta carries one. aeson's @.@ to a @Maybe@ emits @null@, and the
      -- gateway filter keys on key PRESENCE -- so an unconditional
      -- @"machine" .= Nothing@ would make every harness entry look like it
      -- named a machine (and a failure entry already shows the pattern).
      attachMeta key v = case Map.lookup key (erMeta e) of
        Nothing -> v
        Just x  -> case v of
          Object o -> Object (KeyMap.insert (Key.fromText key) x o)
          other    -> other
      attachBoth = attachMeta "machine" . attachMeta "callId"
      withSessionNotice = attachMeta "sessionNotice"
      withMachineAndCallId = withSessionNotice (attachBoth withFailure)
  in case Map.lookup "approval" (erMeta e) of
       Nothing -> withMachineAndCallId
       Just approvalVal -> withSessionNotice $ attachBoth $ object
         [ "messages" .= msgs
         , "harness"  .= erHarness e
         , "op"       .= (Map.lookup "op" (erMeta e) :: Maybe Value)
         , "input"    .= (Map.lookup "input" (erMeta e) :: Maybe Value)
         , "result"   .= (Map.lookup "result" (erMeta e) :: Maybe Value)
         , "channel"  .= (Map.lookup "channel" (erMeta e) :: Maybe Value)
         , "approval" .= approvalVal
         ]

-- | Lift an 'EntryRecord' into a 'TranscriptEntry' with the given direction,
-- model, and payload. The id, timestamp, duration, correlation, and meta are
-- carried over.
--
-- The @model@ is the model that generated (or, for a request, was asked to
-- generate) the entry's messages, taken from the effective envelope at that
-- turn. It reaches the web transcript view as the frontend entry's top-level
-- @model@ field, which labels each LLM message with the model that produced
-- it instead of a fixed "Assistant". Opcode-invocation ('EKHarness') and
-- compaction entries are not LLM messages, so they carry 'Nothing'.
toEntry
  :: Int                    -- ^ conversation cursor AFTER this entry (the branch anchor)
  -> EntryRecord -> Direction -> Maybe ModelId -> Value -> TranscriptEntry
toEntry convLenAfter e dir model payload = TranscriptEntry
  { teId = erId e
  , teTimestamp = erTimestamp e
  , teModel = model
  , teDirection = dir
  , tePayload = payload
  , teDurationMs = erDurationMs e
  , teCorrelation = erCorrelation e
  , teConvLen = Just convLenAfter
  , teMeta = erMeta e
  }

-- | Streaming variant of 'reconstruct': reads conversation lines on demand
-- via the index instead of requiring the full @[Message]@ list in memory.
-- The fold state (start, mEnv) is identical to the pure 'reconstruct' go
-- function. For each 'EntryRecord', reads only the conversation lines
-- @[start, end)@ via 'readConvLines'.
--
-- On a 'readConvLines' error (Left), returns an empty list for that entry
-- (matching the skip-malformed-line behavior of the pure path).
reconstructStreaming
  :: FilePath       -- ^ conversation.jsonl path
  -> FilePath       -- ^ conversation.idx path
  -> [EntryRecord]  -- ^ all entries (small file, read fully)
  -> IO [TranscriptEntry]
reconstructStreaming convPath idxPath entries = do
  lc <- convLineCount idxPath
  withConvIndex convPath idxPath $ \hs -> go hs lc 0 Nothing entries
  where
    go :: ConvIndexHandles -> Int -> Int -> Maybe Envelope -> [EntryRecord] -> IO [TranscriptEntry]
    go _ _ _ _       [] = pure []
    go hs lc start mEnv (e : es) =
      case erKind e of
        EKRequest -> do
          let env = effectiveAtE e mEnv
              end = erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let sys = if envSystem env /= (envSystem =<< mEnv)
                      then envSystem env
                      else Nothing
              tools = if envTools env /= maybe [] envTools mEnv
                        then Just (envTools env)
                        else Nothing
              payload = requestPayload env sys tools (msgsFromEither eMsgs)
              entry = toEntry end e Request (modelOf env) payload
          rest <- go hs lc end (Just env) es
          pure (entry : rest)
        EKResponse -> do
          let end = erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let payload = responsePayload mEnv (msgsFromEither eMsgs) e
              entry = toEntry end e Response (mEnv >>= modelOf) payload
          rest <- go hs lc end mEnv es
          pure (entry : rest)
        EKHarness -> do
          -- erConvLen is a DELTA for harness entries (see the pure
          -- 'reconstruct' above): read that many lines from @start@ and
          -- advance by that much, not to an absolute @erConvLen@.
          let end = start + erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let payload = harnessPayload (msgsFromEither eMsgs) e
              entry = toEntry end e Request Nothing payload
          rest <- go hs lc end mEnv es
          pure (entry : rest)
        EKCompaction -> do
          let end = erConvLen e
              entry = toEntry end e Request Nothing (compactionPayload e)
          rest <- go hs lc end mEnv es
          pure (entry : rest)

    readMsgsH :: ConvIndexHandles -> Int -> Int -> Int -> IO (Either a [Message])
    readMsgsH hs lc s e
      | s >= e = pure (Right [])
      | otherwise = do
          result <- readConvLinesWith hs lc s e
          pure (case result of
                   Right ms -> Right ms
                   Left _   -> Right [])

    msgsFromEither :: Either a [Message] -> [Message]
    msgsFromEither (Right ms) = ms
    msgsFromEither (Left _)   = []

-- | Paginated streaming reconstruction: folds envelopes over ALL entries
-- (pure, no IO — needed for correct envelope deltas), but only reads
-- conversation lines (IO via the index) for the entries in the requested
-- page [@startEntry, startEntry + limit@). This avoids processing 1775
-- entries' conversation lines when only the last 5 are needed.
--
-- Returns the reconstructed TranscriptEntries for the page only.
reconstructStreamingPage
  :: FilePath       -- ^ conversation.jsonl path
  -> FilePath       -- ^ conversation.idx path
  -> [EntryRecord]  -- ^ all entries (small file, read fully)
  -> Int            -- ^ start entry index (0-based, inclusive)
  -> Int            -- ^ limit (max entries to process)
  -> IO [TranscriptEntry]
reconstructStreamingPage convPath idxPath entries startEntry limit = do
  lc <- convLineCount idxPath
  -- Phase 1: fold envelopes over all entries to find the effective
  -- envelope + conversation cursor at the start of the page.
  let (startConv, mEnv, _) = foldToStart entries 0 Nothing startEntry
      pageEntries = take limit (drop startEntry entries)
      endConv = case reverse pageEntries of
        [] -> startConv
        (lastE : _) -> erConvLen lastE
  putStrLn $ "[reconstruct] page entries=" <> show (length pageEntries)
           <> " startEntry=" <> show startEntry
           <> " convLines=" <> show (endConv - startConv)
           <> " convRange=[" <> show startConv <> ".." <> show endConv <> "]"
  -- Phase 2: read conversation lines only for the page entries.
  withConvIndex convPath idxPath $ \hs -> go hs lc startConv mEnv pageEntries
  where
    -- Fold over entries [0, startEntry) to find the conversation cursor
    -- and effective envelope at the page start. Pure — no IO.
    foldToStart :: [EntryRecord] -> Int -> Maybe Envelope -> Int -> (Int, Maybe Envelope, [EntryRecord])
    foldToStart [] start mEnv _ = (start, mEnv, [])
    foldToStart (e : es) start mEnv n
      | n <= 0    = (start, mEnv, e : es)
      | otherwise =
          case erKind e of
            EKRequest ->
              let env = effectiveAtE e mEnv
              in foldToStart es (erConvLen e) (Just env) (n - 1)
            EKResponse ->
              foldToStart es (erConvLen e) mEnv (n - 1)
            EKHarness ->
              foldToStart es (start + erConvLen e) mEnv (n - 1)
            EKCompaction ->
              foldToStart es (erConvLen e) mEnv (n - 1)

    -- Same go as reconstructStreaming, reused for the page entries.
    go :: ConvIndexHandles -> Int -> Int -> Maybe Envelope -> [EntryRecord] -> IO [TranscriptEntry]
    go _ _ _ _       [] = pure []
    go hs lc start mEnv (e : es) =
      case erKind e of
        EKRequest -> do
          let env = effectiveAtE e mEnv
              end = erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let sys = if envSystem env /= (envSystem =<< mEnv)
                      then envSystem env
                      else Nothing
              tools = if envTools env /= maybe [] envTools mEnv
                        then Just (envTools env)
                        else Nothing
              payload = requestPayload env sys tools (msgsFromEither eMsgs)
              entry = toEntry end e Request (modelOf env) payload
          rest <- go hs lc end (Just env) es
          pure (entry : rest)
        EKResponse -> do
          let end = erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let payload = responsePayload mEnv (msgsFromEither eMsgs) e
              entry = toEntry end e Response (mEnv >>= modelOf) payload
          rest <- go hs lc end mEnv es
          pure (entry : rest)
        EKHarness -> do
          -- erConvLen is a DELTA for harness entries (see the pure
          -- 'reconstruct' above): read that many lines from @start@ and
          -- advance by that much, not to an absolute @erConvLen@.
          let end = start + erConvLen e
          eMsgs <- readMsgsH hs lc (capStart start end) end
          let payload = harnessPayload (msgsFromEither eMsgs) e
              entry = toEntry end e Request Nothing payload
          rest <- go hs lc end mEnv es
          pure (entry : rest)
        EKCompaction -> do
          let end = erConvLen e
              entry = toEntry end e Request Nothing (compactionPayload e)
          rest <- go hs lc end mEnv es
          pure (entry : rest)

    readMsgsH :: ConvIndexHandles -> Int -> Int -> Int -> IO (Either a [Message])
    readMsgsH hs lc s e
      | s >= e = pure (Right [])
      | otherwise = do
          result <- readConvLinesWith hs lc s e
          pure (case result of
                   Right ms -> Right ms
                   Left _   -> Right [])

    msgsFromEither :: Either a [Message] -> [Message]
    msgsFromEither (Right ms) = ms
    msgsFromEither (Left _)   = []
