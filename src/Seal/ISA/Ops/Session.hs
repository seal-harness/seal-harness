{-# LANGUAGE OverloadedStrings #-}
-- | The Sessions opcode group. The consolidated entry point is
-- 'sessionManageOp' (\"SESSION_MANAGE\"), which dispatches on an @action@
-- field to one of four handlers: @new@, @list@, @search@, @get@.
--
-- The legacy opcodes ('sessionNewOp', 'sessionListOp', 'sessionSearchOp',
-- 'sessionGetOp') remain as thin shims that delegate to the same handlers.
--
-- All session opcodes are 'Trusted' — harness-internal operations that
-- manage the on-disk session store. 'orRecorded' carries secret-free
-- metadata only (session ids, provider/model labels, entry counts);
-- transcript content returned by the @get@ action goes in 'orParts'
-- (agent-visible) but never in 'orRecorded'.
module Seal.ISA.Ops.Session
  ( -- * Consolidated opcode
    sessionManageOp
    -- * Legacy shims
  , sessionNewOp
  , sessionListOp
  , sessionSearchOp
  , sessionGetOp
    -- * Session send
  , SessionSendDeps (..)
  , sessionSendOp
  ) where

import Control.Monad (join, when)
import Control.Monad.IO.Class (liftIO)
import Data.Aeson
  ( Value (..), object, withObject, (.:), (.:?), (.=) )
import Data.Aeson qualified as A
import Data.Aeson.Key (fromText)
import Data.Aeson.Types (Pair, parseMaybe)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Either (fromRight)
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error (lenientDecode)
import Data.Time (formatTime, defaultTimeLocale)
import Seal.Types.App (App)
import System.Directory (doesFileExist)
import System.FilePath ((</>))

import Seal.Attachment (AttachmentKind (..), AttachmentRef (..), attachmentNote, uploadRelPath)
import Seal.Config.File (defaultRuntimeConfig, loadRuntimeConfig)
import Seal.Config.Machines (MachineName, machineNameText, mkMachineName)
import Seal.Config.Paths
  ( SealPaths, sessionConversationPath, sessionDir, sessionMetaPath
  , resolveChildSessionPath, configFilePath )
import Seal.Core.Paging
  ( Page (..), PageParams (..), clamp, paginate, paginateDesc, windowSize )
import Seal.Core.Types
  ( ModelId (..), OpName (..), SessionId, TrustLevel (..), mkSessionId
  , sessionIdText, SendMode (..), SendPlainOutcome (..), PlainSendRequest (..) )
import Seal.Handles.Transcript (redactMessages)
import Seal.ISA.Opcode
import Seal.ISA.Registry (secretOpcodes)
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), ToolResultPart (..) )
import Seal.Session.Meta (SessionMeta (..))
import Seal.Session.Search (SessionSearchBackend (..))
import Seal.Providers.Registry (resolveDefaultModelForName)
import Seal.Session.Store
  ( defaultSessionSelection, listChildSessions, listSessions, listArchivedSessions
  , newSession, saveSessionMeta )
import Seal.Transcript.ConvIndex (convLineCount, readConvLines)
import Seal.Util.StrictIO (readFileTextStrict, decodeFileStrict)

-- ---------------------------------------------------------------------------
-- Action enum
-- ---------------------------------------------------------------------------

data SessionAction
  = SessNew
  | SessList
  | SessSearch
  | SessGet

parseSessionAction :: Value -> Either Text SessionAction
parseSessionAction v =
  case parseMaybe (withObject "in" (.: "action")) v of
    Just t -> case t :: Text of
      "new"    -> Right SessNew
      "list"   -> Right SessList
      "search" -> Right SessSearch
      "get"    -> Right SessGet
      other    -> Left ("unknown session action: " <> other)
    Nothing -> Left "missing or invalid action field"

-- ---------------------------------------------------------------------------
-- Read order (front-to-back vs back-to-front)
-- ---------------------------------------------------------------------------

-- | Controls whether transcript pagination starts from the beginning
-- (front-to-back) or the end (back-to-front) of the session.
data ReadOrder = OrderAsc | OrderDesc
  deriving stock (Eq, Show)

-- | Parse the @order@ field from the input JSON. Absent → 'OrderDesc'
-- (back-to-front is the default, since the end of the session is usually
-- what the caller wants). Unrecognized values also default to 'OrderDesc'.
parseReadOrder :: Value -> ReadOrder
parseReadOrder v =
  case textField v "order" of
    Just "front-to-back" -> OrderAsc
    Just "back-to-front" -> OrderDesc
    _                    -> OrderDesc

-- | Dispatch to 'paginate' (front-to-back) or 'paginateDesc' (back-to-front).
paginateBy :: ReadOrder -> PageParams -> Int -> Maybe Int -> [a] -> Page a
paginateBy OrderAsc = paginate
paginateBy OrderDesc = paginateDesc

-- | Render the order as a JSON string value for the @orRecorded@ metadata.
renderOrderJson :: ReadOrder -> Text
renderOrderJson OrderAsc = "front-to-back"
renderOrderJson OrderDesc = "back-to-front"

-- ---------------------------------------------------------------------------
-- Page parameters
-- ---------------------------------------------------------------------------

-- | Page parameters for the @get@ action transcript pagination. A flat
-- 50-message default with a 200-message hard ceiling.
sessionPageParams :: PageParams
sessionPageParams = PageParams { ppFloor = 50, ppCeiling = 200, ppCoeff = 0.0 }

-- | Default window size for an around-anchored read (@around_index@):
-- when the caller passes no explicit @limit@, the anchored window covers
-- this many messages. Passed downstream as an explicit limit so the
-- 'sessionPageParams' floor (50) cannot enlarge it.
getAroundDefaultLimit :: Int
getAroundDefaultLimit = 20

-- ---------------------------------------------------------------------------
-- Get render budget
-- ---------------------------------------------------------------------------

-- | Total rendered-output budget for a single @get@ page: the rendered
-- text (header, message body, footer) never exceeds this many UTF-8
-- bytes, so no foreign-session read can flood the caller's context.
-- Oversized windows are cut with a truncation notice instead.
-- 96 KiB (98304 bytes).
getRenderBudgetBytes :: Int
getRenderBudgetBytes = 98304

-- | Per-message render cap: a single message whose rendered text exceeds
-- this many bytes is cut at the cap and marked @[content truncated]@, so
-- one huge tool result cannot consume the whole page budget. 8 KiB
-- (8192 bytes).
getRenderMessageBytes :: Int
getRenderMessageBytes = 8192

-- | Rendered-header cap: the rendered session-meta header line is capped
-- to this many UTF-8 bytes. The header embeds the session description
-- verbatim, and a description is unbounded agent-controlled input —
-- without this cap a single oversized description would blow the page
-- budget ('getRenderBudgetBytes') on its own. 2 KiB (2048 bytes).
getRenderHeaderBytes :: Int
getRenderHeaderBytes = 2048

-- | Byte headroom for the page footer (paging info plus the truncation
-- notice) so a fully-budgeted page still fits within 'getRenderBudgetBytes'
-- once header and footer are appended.
getRenderFooterReserveBytes :: Int
getRenderFooterReserveBytes = 512

-- | Marker line appended to a message whose rendered text was cut at
-- 'getRenderMessageBytes'.
contentTruncatedMarker :: Text
contentTruncatedMarker = "\n[content truncated]"

-- ---------------------------------------------------------------------------
-- Windowed transcript reads
-- ---------------------------------------------------------------------------

-- | A count-selected transcript window plus the pagination metadata the
-- page footer and recorded fields need.
data WindowedRead = WindowedRead
  { wrMessages :: [Message]  -- ^ the window's messages, in transcript order
  , wrMargin :: [Message]    -- ^ the messages just before the window start
                             -- (up to 'redactionScanMargin'), not rendered;
                             -- widens the secret-opcode scan of
                             -- 'redactWindowedRead'
  , wrWindowCount :: !Int   -- ^ count-based window size (line count on the idx path)
  , wrTotal :: !Int         -- ^ total messages (line count on the idx path)
  , wrOffset :: !Int        -- ^ 0-based start index of the window
  , wrHasMore :: !Bool      -- ^ more messages outside the window
  }

-- | Number of messages before the window start that the read also loads
-- ('wrMargin') for the secret-opcode scan: a tool-use block typically
-- precedes its tool-result block in the same or the immediately previous
-- message, so a 2-message margin is enough to associate a window-edge
-- tool result with the tool-use that produced it.
redactionScanMargin :: Int
redactionScanMargin = 2

-- | Resolve the transcript directory a @get@ read should use: the
-- session's own dir when it has a conversation file, otherwise the
-- child (sub-agent) dir when one exists (mirrors the whole-file read's
-- directory choice).
sessionReadDir :: SealPaths -> SessionId -> IO FilePath
sessionReadDir paths sid = do
  let convPath = sessionConversationPath paths sid
  exists <- doesFileExist convPath
  if exists
    then pure (sessionDir paths sid)
    else do
      mChild <- resolveChildSessionPath paths sid
      pure (maybe (sessionDir paths sid) snd mChild)

-- | Resolve the effective window parameters for a transcript read. An
-- around-anchor (@around_index@), when present, overrides the caller's
-- offset: the window becomes @limit@ messages starting at
-- @max 0 (around_index - limit div 2)@, read front-to-back so the
-- anchored message sits at the window's center. The caller's explicit
-- limit is honored; without one the around-mode default is
-- 'getAroundDefaultLimit' (resolved through 'windowSize', so it is
-- passed as an explicit limit — the pagination floor cannot resize it).
-- The start clamps to @[0, max 0 (total - limit)]@, so an anchor before
-- the transcript reads from message 0 and an anchor beyond the end
-- yields the window ending at the tail — out-of-range anchors clamp,
-- never error. Without an anchor the caller's order, offset, and limit
-- pass through unchanged.
effectiveWindowParams
  :: ReadOrder -> PageParams -> Int -> Maybe Int -> Maybe Int -> Int
  -> (ReadOrder, Int, Maybe Int)
effectiveWindowParams order params offset mLimit mAround total =
  case mAround of
    Nothing -> (order, offset, mLimit)
    Just around ->
      let limit = windowSize params total
            (Just (fromMaybe getAroundDefaultLimit mLimit))
          start = clamp 0 (max 0 (total - limit))
            (max 0 (around - limit `div` 2))
      in (OrderAsc, start, Just limit)

-- | Read the count-selected message window from a transcript directory.
-- Window selection is count-based ('paginateBy') on both paths; when
-- @conversation.idx@ exists only the window's byte range is read
-- ('readConvLines'), otherwise the whole file is read and sliced. An
-- around-anchor ('effectiveWindowParams') is translated here — where the
-- message total is known — into an equivalent front-to-back window, so
-- the anchored read runs through the same windowing machinery. On
-- the idx path the counts are the index's line counts — equal to the
-- decoded-message counts for well-formed files, diverging only on
-- malformed lines (accepted: guard behavior is identical, only the
-- count-based totals can differ). Any index read failure (missing
-- conversation file, corrupt index) falls back to the whole-file read.
-- Both paths also load a 'redactionScanMargin'-sized margin of messages
-- before the window start ('wrMargin').
readTranscriptWindow
  :: ReadOrder -> PageParams -> Int -> Maybe Int -> Maybe Int -> FilePath -> IO WindowedRead
readTranscriptWindow order params offset mLimit mAround dir = do
  let convPath = dir </> "conversation.jsonl"
      idxPath = dir </> "conversation.idx"
  idxExists <- doesFileExist idxPath
  if not idxExists
    then viaWholeFile
    else do
      lineTotal <- convLineCount idxPath
      if lineTotal <= 0
        then viaWholeFile
        else do
          -- Window selection is pure count math; the unit list reuses
          -- 'paginateBy' itself so the idx path cannot drift from the
          -- whole-file path's windowing.
          let (order', offset', mLimit') =
                effectiveWindowParams order params offset mLimit mAround lineTotal
              page = paginateBy order' params offset' mLimit' (replicate lineTotal ())
              start = pgOffset page
              count = length (pgItems page)
              marginStart = max 0 (start - redactionScanMargin)
          eMsgs <- readConvLines convPath idxPath marginStart (start + count)
          case eMsgs of
            Right msgs ->
              let margin = take (start - marginStart) msgs
                  window = drop (start - marginStart) msgs
              in pure WindowedRead
                { wrMessages = window
                , wrMargin = margin
                , wrWindowCount = count
                , wrTotal = lineTotal
                , wrOffset = start
                , wrHasMore = pgHasMore page
                }
            Left _ -> viaWholeFile
  where
    viaWholeFile = do
      msgs <- readMessagesFromDir dir
      let (order', offset', mLimit') =
            effectiveWindowParams order params offset mLimit mAround (length msgs)
          page = paginateBy order' params offset' mLimit' msgs
          start = pgOffset page
          marginStart = max 0 (start - redactionScanMargin)
      pure WindowedRead
        { wrMessages = pgItems page
        , wrMargin = take (start - marginStart) (drop marginStart msgs)
        , wrWindowCount = length (pgItems page)
        , wrTotal = pgTotal page
        , wrOffset = start
        , wrHasMore = pgHasMore page
        }

-- | Redact secret-opcode tool results from a windowed read's messages
-- before rendering: 'redactMessages' scans the window plus its pre-window
-- margin ('wrMargin') for 'CbToolUse' blocks of secret opcodes and
-- replaces the matching 'CbToolResult' parts inside the window with the
-- transcript placeholder. Foreign transcripts written before their
-- handle had secret ops configured would otherwise leak raw secret-op
-- results to any reader. The margin is only scanned, never rendered.
redactWindowedRead :: WindowedRead -> WindowedRead
redactWindowedRead wr = wr
  { wrMessages =
      redactMessages secretOpcodes (wrMargin wr <> wrMessages wr) (wrMessages wr)
  }

-- ---------------------------------------------------------------------------
-- Search result cap + snippet clamp
-- ---------------------------------------------------------------------------

-- | Maximum number of result rows (backend matches + child matches
-- combined, in that order) a single search renders. A broad query can
-- match the whole session store; without a cap every row (meta line +
-- snippet) would flood the caller's context. Excess matches are reported
-- in the footer and as @match_total@ in 'orRecorded'.
searchResultCap :: Int
searchResultCap = 20

-- | Maximum length, in characters of snippet content, of a rendered
-- search-result snippet. Backend snippets arrive up to ~200 chars; the
-- render clamp (via 'truncateSnippet') keeps every result a short
-- reference — the full transcript still requires a targeted @get@.
searchSnippetCap :: Int
searchSnippetCap = 120

-- ---------------------------------------------------------------------------
-- Handlers (shared between SESSION_MANAGE and legacy shims)
-- ---------------------------------------------------------------------------

-- | Parse the @machine@ field of a session-creation request: the execution
-- machine the new session should run on.
--
-- Absent or blank means "let it resolve at call time", which is what every
-- session created before this argument existed does — the machine follows
-- @machines.toml@ until something pins it. A named machine is recorded on the
-- session, so it keeps running where it started even if the config default
-- changes later.
--
-- Only the *name* is validated here (charset and length). Whether a machine of
-- that name is configured is decided when the session first runs, exactly as
-- for a session created in the web UI: a session whose machine has since been
-- removed fails with a message naming it rather than silently running
-- somewhere else. Validating against the registry here would make session
-- creation depend on @machines.toml@ being readable, which it otherwise need
-- not be.
parseMachineField :: Value -> Either Text (Maybe MachineName)
parseMachineField v = case textField v "machine" of
  Nothing -> Right Nothing
  Just raw
    | T.null (T.strip raw) -> Right Nothing
    | otherwise -> either (Left . ("invalid machine: " <>)) (Right . Just)
                     (mkMachineName (T.strip raw))

handleNew :: SealPaths -> Value -> App OpResult
handleNew paths v = case parseMachineField v of
  Left err -> pure (OpResult [TrpText err] True (object []))
  Right mMachine -> do
    -- Provider and model default to the operator's configured defaults, the
    -- same pair the web's new-session path resolves: naming neither means
    -- "the system default", not a hardcoded pair that may not even be
    -- installed. A provider the caller names keeps its own default model.
    eCfg <- liftIO (loadRuntimeConfig (configFilePath paths))
    let cfg = fromRight defaultRuntimeConfig eCfg
        (cfgProv, cfgModel) = defaultSessionSelection cfg
        mProvider = textField v "provider"
        provider = fromMaybe cfgProv mProvider
        -- A caller that names a provider but no model gets THAT provider's
        -- default, not the configured default model (which belongs to the
        -- configured provider). Naming neither gets the config's pair.
        model = case textField v "model" of
          Just m -> m
          Nothing -> case mProvider of
            Nothing -> cfgModel
            Just _  -> let ModelId t = resolveDefaultModelForName cfg provider in t
        channel = fromMaybe "api" (textField v "channel")
        mDesc = textField v "description"
    meta <- liftIO (newSession paths provider model channel Nothing mMachine)
    let meta' = case mDesc of
          Just d | not (T.null (T.strip d)) -> meta { smDescription = Just d }
          _ -> meta
    case mDesc of
      Just d | not (T.null (T.strip d)) -> liftIO (saveSessionMeta paths meta')
      _ -> pure ()
    let rendered = renderSessionMeta meta'
        recorded = object
          [ "session_id" .= sessionIdText (smId meta')
          , "provider" .= smProvider meta'
          , "model" .= smModel meta'
          , "channel" .= smChannel meta'
          , "description" .= smDescription meta'
          , "machine" .= fmap machineNameText (smMachine meta')
          ]
    pure (OpResult [TrpText rendered] False recorded)

handleList :: SealPaths -> Value -> App OpResult
handleList paths v = do
  let archived = fromMaybe False (boolField v "archived")
      includeChildren = fromMaybe False (boolField v "include_children")
  metas <- liftIO (if archived then listArchivedSessions paths else listSessions paths)
  children <- if includeChildren
                then liftIO (listChildSessions paths)
                else pure []
  let parentLines = map renderSessionMeta metas
      childLines = [ renderChildSummary parentSid childSid
                   | (parentSid, childSid) <- children ]
      allLines = parentLines <> childLines
      rendered = case allLines of
        [] -> "(no sessions found)"
        _ -> T.intercalate "\n" allLines
      recorded = object
        [ "count" .= length metas
        , "archived" .= archived
        , "include_children" .= includeChildren
        , "child_count" .= length children
        , "session_ids" .= fmap (sessionIdText . smId) metas
        ]
  pure (OpResult [TrpText rendered] False recorded)

-- | Search sessions by query. The sessions in the current session's
-- lineage are excluded from both transcript matches and child (sub-agent)
-- matches — a session never sees its own contents, nor its ancestors',
-- in search results. The lineage is ordered self-first (the current
-- session is the head); an empty lineage excludes nothing. Results are
-- capped at 'searchResultCap' rendered rows (backend matches first, then
-- child matches) with a footer when matches were cut; every rendered
-- snippet is clamped to 'searchSnippetCap' characters of content.
handleSearch :: SessionSearchBackend -> SealPaths -> [SessionId] -> Value -> App OpResult
handleSearch searchBackend paths lineage v = do
  let q = fromMaybe "" (textField v "query")
  if T.null (T.strip q)
    then pure (OpResult [TrpText "search: query is empty"] True (object []))
    else do
      let archived = fromMaybe False (boolField v "archived")
          qLower = T.toCaseFold (T.strip q)
      rawMatched <- liftIO (ssbSearch searchBackend paths q archived)
      children <- liftIO (listChildSessions paths)
      childResults <- liftIO (mapM (searchChildSession paths qLower) children)
      let excluded = lineage
          matched = [ (m, snip) | (m, snip) <- rawMatched, smId m `notElem` excluded ]
          childMatched = [ (p, c, snip) | (p, c, Just snip) <- childResults, c `notElem` excluded ]
          matchTotal = length matched + length childMatched
          shownMatched = take searchResultCap matched
          shownChildMatched =
            take (max 0 (searchResultCap - length shownMatched)) childMatched
          shownCount = length shownMatched + length shownChildMatched
          capFooter
            | matchTotal > searchResultCap =
                "\n\n(showing " <> T.pack (show shownCount) <> " of "
                  <> T.pack (show matchTotal) <> " matches — refine your query)"
            | otherwise = ""
          rendered
            | null matched && null childMatched = "(no sessions found)"
            | otherwise = T.intercalate "\n\n"
                ([ renderSessionMeta m <> "\n  snippet: "
                     <> truncateSnippet searchSnippetCap snip
                 | (m, snip) <- shownMatched ]
                <> [ renderChildSummary p c <> "\n  snippet: "
                       <> truncateSnippet searchSnippetCap snip
                   | (p, c, snip) <- shownChildMatched ])
                <> capFooter
          recorded = object
            [ "query" .= q
            , "archived" .= archived
            , "match_count" .= shownCount
            , "match_total" .= matchTotal
            , "session_ids" .= fmap (sessionIdText . smId . fst) shownMatched
            ]
      pure (OpResult [TrpText rendered] False recorded)

-- | Refusal message for a session attempting to read its own transcript.
-- Reading own transcript content appends the read result to that same
-- transcript, so each successive read includes the outputs of every
-- previous read — an unbounded feedback loop that can exhaust the context
-- window in minutes.
selfReadRefusal :: Text
selfReadRefusal =
  T.concat
    [ "cannot read the transcript of the current session: a session reading "
    , "its own transcript appends the result to that same transcript, "
    , "creating an unbounded feedback loop. Use SESSION_MANAGE action=list "
    , "or search to find other sessions, or AGENT_STATUS for sub-agent progress."
    ]

-- | Refusal message for a session attempting to read the transcript of an
-- ancestor session (its spawner, or any earlier generation). The ancestor
-- transcript can contain reads of this session's own work; reading it
-- back appends those reads to this session's transcript in the same
-- feedback loop the self-read guard exists to prevent.
ancestorReadRefusal :: SessionId -> Text
ancestorReadRefusal sid =
  T.concat
    [ "cannot read the transcript of an ancestor session ("
    , sessionIdText sid
    , " is in this session's lineage): the ancestor transcript can contain "
    , "reads of your own work, and reading it back appends those reads to "
    , "your transcript in a loop. Use SESSION_MANAGE action=list or search "
    , "for unrelated sessions, or AGENT_STATUS for sub-agent progress."
    ]

handleGet :: SealPaths -> [SessionId] -> Value -> App OpResult
handleGet paths lineage v = do
  let mSidText = textField v "session_id"
      offset = fromMaybe 0 (intField v "offset")
      mLimit = intField v "limit"
      mAround = intField v "around_index"
      order = parseReadOrder v
  case mSidText >>= either (const Nothing) Just . mkSessionId . T.strip of
    Nothing -> pure (OpResult [TrpText "invalid session id"] True (object []))
    Just sid
      | self : _ <- lineage, sid == self -> pure (OpResult [TrpText selfReadRefusal] True (object
          [ "session_id" .= sessionIdText sid
          , "self_read" .= True
          ]))
      | sid `elem` lineage -> pure (OpResult
          [TrpText (ancestorReadRefusal sid)] True (object
          [ "session_id" .= sessionIdText sid
          , "ancestor_read" .= True
          ]))
      | otherwise -> do
      metaExists <- liftIO (doesFileExist (sessionMetaPath paths sid))
      mMeta <- if not metaExists
                 then pure Nothing
                 else liftIO (decodeFileStrict (sessionMetaPath paths sid))
      case mMeta of
        Just meta -> do
          dir <- liftIO (sessionReadDir paths sid)
          wr <- liftIO (readTranscriptWindow order sessionPageParams offset mLimit mAround dir)
          pure (renderGetPage (renderSessionMeta meta) order offset mAround
            [ "session_id" .= sessionIdText sid
            , "provider" .= smProvider meta
            , "model" .= smModel meta
            ] (redactWindowedRead wr))
        Nothing -> do
          mChild <- liftIO (resolveChildSessionPath paths sid)
          case mChild of
            Nothing -> pure (OpResult
              [TrpText ("session not found: " <> sessionIdText sid)] True
              (object ["session_id" .= sessionIdText sid]))
            Just (parentSid, childDir) -> do
              wr <- liftIO (readTranscriptWindow order sessionPageParams offset mLimit mAround childDir)
              pure (renderGetPage
                ("[child session of " <> sessionIdText parentSid <> "] " <> sessionIdText sid)
                order offset mAround
                [ "session_id" .= sessionIdText sid
                , "child_of" .= sessionIdText parentSid
                ] (redactWindowedRead wr))

-- | Assemble the @get@ page from a windowed read: header line (capped at
-- 'getRenderHeaderBytes' UTF-8 bytes), byte-budgeted message body, and
-- footer (the count-based paging footer plus a truncation notice when the
-- byte budget cut the body). The @userOffset@ is the caller-supplied
-- offset, used for the footer's paging guidance; @mAround@ is the
-- caller-supplied @around_index@ anchor — when present the window was
-- read front-to-back around that anchor, the footer points at
-- @around_index@ for the adjacent windows, and the recorded metadata
-- reports the effective window start plus the echoed anchor. The
-- recorded metadata stays content-free; @truncated@ is true when any
-- output was cut — the header, a single message, or the page budget.
renderGetPage :: Text -> ReadOrder -> Int -> Maybe Int -> [Pair] -> WindowedRead -> OpResult
renderGetPage rawHeader order userOffset mAround extraRecorded wr =
  let (header, headerTruncated) = capHeader getRenderHeaderBytes rawHeader
      bodyBudget = max minBodyBudget
        (getRenderBudgetBytes - utf8Bytes header - getRenderFooterReserveBytes)
      minBodyBudget = getRenderMessageBytes + utf8Bytes contentTruncatedMarker + 2
      br = renderBudgetedWindow bodyBudget getRenderMessageBytes (wrOffset wr) (wrMessages wr)
      pageTruncated = headerTruncated || brAnyTruncated br || brBudgetHit br
      body = T.intercalate "\n\n" (brParts br)
      effOrder = maybe order (const OrderAsc) mAround
      countFooter = case mAround of
        Just _  -> renderAroundPageFooter (wrOffset wr) (wrWindowCount wr) (wrTotal wr)
        Nothing -> renderPageFooter order (wrOffset wr) userOffset
          (wrWindowCount wr) (wrTotal wr) (wrHasMore wr)
      footer
        | brBudgetHit br =
            countFooter <> "\n[output truncated at " <> T.pack (show (brRenderedBytes br))
              <> " bytes — narrow the window (limit / offset / around_index) for the part you need]"
        | otherwise = countFooter
      rendered = T.intercalate "\n\n" (filter (not . T.null) [header, body, footer])
      recorded = object
        ( extraRecorded <>
          [ "order" .= renderOrderJson effOrder
          , "offset" .= wrOffset wr
          ] <>
          maybe [] (\a -> ["around_index" .= a]) mAround <>
          [ "limit" .= wrWindowCount wr
          , "total_messages" .= wrTotal wr
          , "has_more" .= wrHasMore wr
          , "truncated" .= pageTruncated
          ] )
  in OpResult [TrpText rendered] False recorded

-- ---------------------------------------------------------------------------
-- Authorize gate helpers
-- ---------------------------------------------------------------------------

authorizeSearch :: Value -> Either Text ()
authorizeSearch v =
  case textField v "query" of
    Nothing -> Left "search requires {query:string}"
    Just q
      | T.null (T.strip q) -> Left "search: query is empty"
      | otherwise -> Right ()

authorizeGet :: Value -> Either Text ()
authorizeGet v =
  case textField v "session_id" of
    Nothing -> Left "get requires {session_id:string}"
    Just sid
      | T.null (T.strip sid) -> Left "get: session_id is empty"
      | otherwise -> Right ()

-- | Authorize gate for SESSION_MANAGE — dispatches per-action validation.
authorizeManage :: Value -> Either Text ()
authorizeManage v =
  case parseSessionAction v of
    Left e -> Left e
    Right action -> case action of
      SessNew    -> Right ()
      SessList   -> Right ()
      SessSearch -> authorizeSearch v
      SessGet    -> authorizeGet v

-- ---------------------------------------------------------------------------
-- Consolidated opcode: SESSION_MANAGE
-- ---------------------------------------------------------------------------

-- | SESSION_MANAGE: action-based entry point for all session operations.
-- The @lineage@ is the current session's chain, self first — the head is
-- the current session.
sessionManageOp :: SealPaths -> SessionSearchBackend -> [SessionId] -> Opcode
sessionManageOp paths searchBackend lineage = TrustedOpcode
  { toName = OpName "SESSION_MANAGE"
  , toTrust = Trusted
  , toDesc = "Manage sessions. Use action to select: new (create session), list (enumerate), search (by text), get (read transcript with pagination). For get, reads are anchor-based: pass around_index to center the window on a global message index (the #N the transcript renders); the default back-to-front read (order=back-to-front, offset=0, most recent messages first) is the tail anchor — the window ending at the newest message — and offset remains for literal absolute paging. A session cannot read its own transcript or any ancestor's — get on a session in this session's lineage is refused, and search never includes this session's lineage in its results. Search renders at most 20 result rows."
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "action" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["new", "list", "search", "get"] :: [Text])
              , "description" .= ("Operation to perform." :: Text)
              ]
          , fromText "provider" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Provider label (new). Default: the configured default provider." :: Text)
              ]
          , fromText "model" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Model id (new). Default: the chosen provider's default model." :: Text)
              ]
          , fromText "channel" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Channel label (new). Default: \"api\"." :: Text)
              ]
          , fromText "description" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Session title (new)." :: Text)
              ]
          , fromText "machine" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Execution machine to run the new session on (new). Omit to follow machines.toml's default; a name here pins the session to that machine for its life." :: Text)
              ]
          , fromText "archived" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("List/search archived sessions (list/search). Default: false." :: Text)
              ]
          , fromText "include_children" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("Also enumerate child (sub-agent) transcripts nested under sessions/*/agents/ (list). Default: false." :: Text)
              ]
          , fromText "query" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Search query (search)." :: Text)
              ]
          , fromText "session_id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Session id to read (get). Cannot be a session in this session's lineage (self or an ancestor)." :: Text)
              ]
          , fromText "offset" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Message offset, 0-based (get). In front-to-back mode, counts from start; in back-to-front mode, counts from end. Default: 0. Literal absolute paging; around_index is the anchor form." :: Text)
              ]
          , fromText "around_index" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Center the read window on this global message index (0-based, the same #N the transcript renders). Overrides offset. Clamps to the transcript. Default limit 20 in this mode." :: Text)
              ]
          , fromText "limit" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Max messages to return (get). Default: 50, max: 200." :: Text)
              ]
          , fromText "order" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["front-to-back", "back-to-front"] :: [Text])
              , "description" .= ("Read direction (get). front-to-back: offset from start. back-to-front: offset from end. Default: back-to-front." :: Text)
              ]
          ]
      , "required" .= (["action"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeManage
  , toBlocking = False
  , toRun = \_ v ->
      case parseSessionAction v of
        Left e -> pure (OpResult [TrpText e] True (object []))
        Right action -> case action of
          SessNew    -> handleNew paths v
          SessList   -> handleList paths v
          SessSearch -> handleSearch searchBackend paths lineage v
          SessGet    -> handleGet paths lineage v
  }

-- ---------------------------------------------------------------------------
-- Legacy shims (backward compatibility)
-- ---------------------------------------------------------------------------

-- | SESSION_NEW (legacy shim): delegates to the new handler.
sessionNewOp :: SealPaths -> Opcode
sessionNewOp paths = TrustedOpcode
  { toName = OpName "SESSION_NEW"
  , toTrust = Trusted
  , toDesc = "Create a new session with its own transcript and working directory. Returns the session id and metadata. (Legacy — prefer SESSION_MANAGE with action=\"new\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "provider" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Provider label (e.g. \"anthropic\", \"ollama\"). Defaults to the configured default provider." :: Text)
              ]
          , fromText "model" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Model id. Defaults to the chosen provider's default model." :: Text)
              ]
          , fromText "channel" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Channel label for the session (e.g. \"cli\", \"web\"). Defaults to \"api\"." :: Text)
              ]
          , fromText "description" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Optional human-readable description / title for the session." :: Text)
              ]
          , fromText "machine" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("Execution machine to run the new session on. Omit to follow machines.toml's default; a name here pins the session to that machine for its life." :: Text)
              ]
          ]
      ]
  , toOutSchema = object []
  , toAuthorize = const (Right ())
  , toBlocking = False
  , toRun = \_ v -> handleNew paths v
  }

-- | SESSION_LIST (legacy shim): delegates to the list handler.
sessionListOp :: SealPaths -> Opcode
sessionListOp paths = TrustedOpcode
  { toName = OpName "SESSION_LIST"
  , toTrust = Trusted
  , toDesc = "List all sessions (newest first). Set archived=true to list archived sessions instead of active ones. (Legacy — prefer SESSION_MANAGE with action=\"list\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "archived" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("When true, list archived sessions instead of active ones. Default: false." :: Text)
              ]
          , fromText "include_children" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("Also enumerate child (sub-agent) transcripts nested under sessions/*/agents/. Default: false." :: Text)
              ]
          ]
      ]
  , toOutSchema = object []
  , toAuthorize = const (Right ())
  , toBlocking = False
  , toRun = \_ v -> handleList paths v
  }

-- | SESSION_SEARCH (legacy shim): delegates to the search handler. The
-- @lineage@ is the current session's chain, self first.
sessionSearchOp :: SealPaths -> SessionSearchBackend -> [SessionId] -> Opcode
sessionSearchOp paths searchBackend lineage = TrustedOpcode
  { toName = OpName "SESSION_SEARCH"
  , toTrust = Trusted
  , toDesc = "Search sessions by text query. Full-transcript search across all messages (user, assistant, tool calls, tool results) and session descriptions. Case-insensitive. Uses engram semantic search when available, falls back to ripgrep literal search, then in-memory scan. Never includes this session's lineage (self or ancestors) in its results. Renders at most 20 result rows with a footer when more matched. (Legacy — prefer SESSION_MANAGE with action=\"search\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "query" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The search query (case-insensitive substring match)." :: Text)
              ]
          , fromText "archived" .= object
              [ "type" .= ("boolean" :: Text)
              , "description" .= ("When true, search archived sessions instead of active ones. Default: false." :: Text)
              ]
          ]
      , "required" .= (["query"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeSearch
  , toBlocking = False
  , toRun = \_ v -> handleSearch searchBackend paths lineage v
  }

-- | SESSION_GET (legacy shim): delegates to the get handler. The @lineage@
-- is the current session's chain, self first.
sessionGetOp :: SealPaths -> [SessionId] -> Opcode
sessionGetOp paths lineage = TrustedOpcode
  { toName = OpName "SESSION_GET"
  , toTrust = Trusted
  , toDesc = "Read a session's transcript (conversation messages) with pagination. Returns a metadata header followed by rendered messages. Reads are anchor-based: pass around_index to center the window on a global message index (the #N the transcript renders); the default back-to-front read (order=back-to-front, offset=0) is the tail anchor — the window ending at the newest message — and offset remains for literal absolute paging. A session cannot read its own transcript or any ancestor's. (Legacy — prefer SESSION_MANAGE with action=\"get\".)"
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "session_id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The session id to read." :: Text)
              ]
          , fromText "offset" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("0-based message offset. In front-to-back mode, counts from start; in back-to-front mode, counts from end. Default: 0. Literal absolute paging; around_index is the anchor form." :: Text)
              ]
          , fromText "around_index" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Center the read window on this global message index (0-based, the same #N the transcript renders). Overrides offset. Clamps to the transcript. Default limit 20 in this mode." :: Text)
              ]
          , fromText "limit" .= object
              [ "type" .= ("integer" :: Text)
              , "description" .= ("Maximum number of messages to return. Default: 50, max: 200." :: Text)
              ]
          , fromText "order" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["front-to-back", "back-to-front"] :: [Text])
              , "description" .= ("Read direction. front-to-back: offset from start. back-to-front: offset from end. Default: back-to-front." :: Text)
              ]
          ]
      , "required" .= (["session_id"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeGet
  , toBlocking = False
  , toRun = \_ v -> handleGet paths lineage v
  }

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- | Extract a string field from a JSON object. Returns 'Nothing' when the
-- field is absent or the value is not a string.
textField :: Value -> Text -> Maybe Text
textField v key = join (parseMaybe (withObject "in" (.:? fromText key)) v)

-- | Extract a boolean field from a JSON object.
boolField :: Value -> Text -> Maybe Bool
boolField v key = join (parseMaybe (withObject "in" (.:? fromText key)) v)

-- | Extract an integer field from a JSON object.
intField :: Value -> Text -> Maybe Int
intField v key = join (parseMaybe (withObject "in" (.:? fromText key)) v)

-- | Render a SessionMeta as a compact one-line summary.
renderSessionMeta :: SessionMeta -> Text
renderSessionMeta m =
  let sid = sessionIdText (smId m)
      desc = fromMaybe "(no description)" (smDescription m)
      created = T.pack (formatTime defaultTimeLocale "%Y-%m-%d %H:%M" (smCreatedAt m))
      active = T.pack (formatTime defaultTimeLocale "%Y-%m-%d %H:%M" (smLastActive m))
  in sid <> " | " <> smProvider m <> "/" <> smModel m
       <> " | " <> desc
       <> " | created: " <> created <> " | last active: " <> active

-- | Search a child (sub-agent) session's transcript for the query string.
-- Returns 'Just snippet' when the first user message matches, 'Nothing'
-- otherwise. The child is identified by its parent + child SessionId pair.
searchChildSession
  :: SealPaths -> Text -> (SessionId, SessionId) -> IO (SessionId, SessionId, Maybe Text)
searchChildSession paths qLower (parentSid, childSid) = do
  mSnippet <- firstUserSnippet paths childSid
  let snippetLower = maybe "" T.toCaseFold mSnippet
      snippetMatch = qLower `T.isInfixOf` snippetLower
  pure (parentSid, childSid, if snippetMatch then mSnippet else Nothing)

-- | Render a one-line summary for a child (sub-agent) session, attributing it
-- to its parent. The marker @[child of \<parent\>]@ distinguishes child
-- sessions from top-level ones in SESSION_LIST / SESSION_SEARCH output.
renderChildSummary :: SessionId -> SessionId -> Text
renderChildSummary parentSid childSid =
  "[child of " <> sessionIdText parentSid <> "] " <> sessionIdText childSid

-- | Extract the first user message's text from a session's
-- @conversation.jsonl@. Returns 'Nothing' when the session has no
-- conversation or no user message with text content. Falls back to the
-- child (sub-agent) transcript path when the top-level conversation file
-- does not exist.
firstUserSnippet :: SealPaths -> SessionId -> IO (Maybe Text)
firstUserSnippet paths sid = do
  let convPath = sessionConversationPath paths sid
  exists <- doesFileExist convPath
  if exists
    then firstUserSnippetFromDir (sessionDir paths sid)
    else do
      mChild <- resolveChildSessionPath paths sid
      case mChild of
        Just (_, childDir) -> firstUserSnippetFromDir childDir
        Nothing            -> pure Nothing

-- | Extract the first user message's text from a @conversation.jsonl@ in the
-- given directory. Returns 'Nothing' when the file is absent or has no user
-- message with text content.
firstUserSnippetFromDir :: FilePath -> IO (Maybe Text)
firstUserSnippetFromDir dir = do
  let convPath = dir </> "conversation.jsonl"
  exists <- doesFileExist convPath
  if not exists
    then pure Nothing
    else do
      raw <- readFileTextStrict convPath
      let msgs = mapMaybe decodeMsg (T.lines raw)
      pure (snippetFromMessages msgs)

-- | Extract the first user message's text from a list of messages.
snippetFromMessages :: [Message] -> Maybe Text
snippetFromMessages msgs =
  case filter (\m -> msgRole m == User) msgs of
    (m : _) -> case [t | CbText t <- msgContent m] of
      (t : _) -> Just (truncateSnippet 120 t)
      []      -> Nothing
    [] -> Nothing

-- | Truncate a snippet to at most @n@ characters, appending an ellipsis.
truncateSnippet :: Int -> Text -> Text
truncateSnippet n t
  | T.length t <= n = t
  | otherwise       = T.take n t <> "…"

-- | The outcome of rendering a message window under the byte budget.
data BudgetedRender = BudgetedRender
  { brParts :: [Text]        -- ^ rendered messages, in window order
  , brAnyTruncated :: !Bool  -- ^ any content was cut (per message or budget)
  , brBudgetHit :: !Bool     -- ^ the budget stopped further messages
  , brRenderedBytes :: !Int  -- ^ UTF-8 bytes of the rendered body
  }

-- | Render window messages in order under the byte budget: each message
-- is capped at @perMsgCap@ bytes (marked 'contentTruncatedMarker' when
-- cut), and rendering stops before the first message that would push the
-- accumulated body past @bodyBudget@. Callers floor the budget so at
-- least one (capped) message always renders.
renderBudgetedWindow :: Int -> Int -> Int -> [Message] -> BudgetedRender
renderBudgetedWindow bodyBudget perMsgCap displayOffset = go 0 0 False []
  where
    go _ acc anyTrunc out [] =
      BudgetedRender (reverse out) anyTrunc False acc
    go relIdx acc anyTrunc out (m : rest) =
      let rendered = renderMessage displayOffset relIdx m
          (capped, msgTrunc) = capMessage perMsgCap rendered
          separator = if null out then 0 else 2
          acc' = acc + separator + utf8Bytes capped
      in if acc' > bodyBudget
           then BudgetedRender (reverse out) anyTrunc True acc
           else go (relIdx + 1) acc' (anyTrunc || msgTrunc) (capped : out) rest

-- | Cap a single rendered message at @perMsgCap@ UTF-8 bytes, appending
-- the truncation marker when the text was cut.
capMessage :: Int -> Text -> (Text, Bool)
capMessage perMsgCap rendered
  | utf8Bytes rendered > perMsgCap =
      (truncateToBytes perMsgCap rendered <> contentTruncatedMarker, True)
  | otherwise = (rendered, False)

-- | Cap the rendered header at @cap@ UTF-8 bytes, marker included: an
-- oversized header is cut to @cap@ minus the marker's bytes and
-- 'contentTruncatedMarker' is appended, so the capped header never
-- exceeds @cap@ even with the marker (same technique as 'capMessage').
capHeader :: Int -> Text -> (Text, Bool)
capHeader cap raw
  | utf8Bytes raw > cap =
      ( truncateToBytes (cap - utf8Bytes contentTruncatedMarker) raw
          <> contentTruncatedMarker
      , True )
  | otherwise = (raw, False)

-- | Truncate text to at most @cap@ UTF-8 bytes without splitting a code
-- point (the cut walks back over continuation bytes).
truncateToBytes :: Int -> Text -> Text
truncateToBytes cap t =
  let bs = TE.encodeUtf8 t
  in if BS.length bs <= cap
       then t
       else TE.decodeUtf8With lenientDecode (BS.take (cutBoundary cap bs) bs)

-- | The largest cut point @<= cap@ that does not split a UTF-8 code
-- point: walks back from @cap@ while the byte at the cut is a
-- continuation byte (@0b10xxxxxx@).
cutBoundary :: Int -> BS.ByteString -> Int
cutBoundary cap bs = go (min cap (BS.length bs))
  where
    go p
      | p <= 0 = 0
      | p >= BS.length bs = p
      | isContinuation (BS.index bs p) = go (p - 1)
      | otherwise = p
    isContinuation w = w >= 0x80 && w <= 0xBF

-- | UTF-8 encoded byte length of a text.
utf8Bytes :: Text -> Int
utf8Bytes = BS.length . TE.encodeUtf8

-- | Read all messages from a @conversation.jsonl@ in the given directory.
-- Returns @[]@ when the file is absent.
readMessagesFromDir :: FilePath -> IO [Message]
readMessagesFromDir dir = do
  let convPath = dir </> "conversation.jsonl"
  exists <- doesFileExist convPath
  if not exists
    then pure []
    else do
      raw <- readFileTextStrict convPath
      pure (mapMaybe decodeMsg (T.lines raw))

-- | Decode a JSON line into a Message.
decodeMsg :: Text -> Maybe Message
decodeMsg line = A.decode (BL.fromStrict (TE.encodeUtf8 line))

-- | Render a single message as readable text. The index is the 0-based
-- position within the full transcript (offset + relative index), shown
-- so the model can reference specific messages.
renderMessage :: Int -> Int -> Message -> Text
renderMessage offset relIdx msg =
  let globalIdx = offset + relIdx
      roleStr = case msgRole msg of
        User      -> "User"
        Assistant -> "Assistant"
      contentText = T.intercalate "\n" (map renderBlock (msgContent msg))
  in "## [" <> roleStr <> "] (#" <> T.pack (show globalIdx) <> ")\n" <> contentText

-- | Render a content block as readable text.
renderBlock :: ContentBlock -> Text
renderBlock (CbText t) = t
renderBlock (CbThinking t) = "[thinking] " <> t
renderBlock (CbToolUse{cbName = OpName n}) = "[tool call: " <> n <> "]"
renderBlock (CbToolResult{cbParts = parts, cbIsError = isErr}) =
  let label = if isErr then "[tool error]" else "[tool result]"
      content = T.intercalate "\n" [t | TrpText t <- parts]
  in if T.null content then label else label <> " " <> content
renderBlock (CbAttachment{cbAttachment = ref}) = case _attachmentRef_kind ref of
  KindImage -> "[attached image: " <> uploadRelPath (_attachmentRef_file ref) <> "]"
  KindFile -> attachmentNote ref

-- | Render the pagination footer, telling the model how to page further.
-- The @displayOffset@ is the 0-based index in the transcript where the
-- window starts (used for "messages X-Y"). The @userOffset@ is the offset
-- value the caller passed (used for "read with offset=Z" guidance) — in
-- front-to-back mode these are the same; in back-to-front mode they differ.
renderPageFooter :: ReadOrder -> Int -> Int -> Int -> Int -> Bool -> Text
renderPageFooter order displayOffset userOffset count total hasMore
  | total == 0 = "(0 messages in transcript)"
  | count == 0 = pastEndMsg
  | hasMore    = moreMsg
  | otherwise  = endMsg
  where
    nextOffset = userOffset + count
    rangeText  = T.pack (show (displayOffset + 1)) <> "-"
                   <> T.pack (show (displayOffset + count))
    totalText  = T.pack (show total)
    pastEndMsg = case order of
      OrderAsc ->
        "[offset " <> T.pack (show userOffset) <> " is past end of transcript ("
          <> totalText <> " messages); read with offset=0 to start over]"
      OrderDesc ->
        "[offset " <> T.pack (show userOffset) <> " is past the beginning of transcript ("
          <> totalText <> " messages); read with offset=0 to start from the end]"
    moreMsg = case order of
      OrderAsc ->
        "[messages " <> rangeText <> " of " <> totalText <> "; "
          <> T.pack (show (total - displayOffset - count))
          <> " more - read with offset=" <> T.pack (show nextOffset)
          <> " for the next window]"
      OrderDesc ->
        "[messages " <> rangeText <> " of " <> totalText <> "; "
          <> T.pack (show displayOffset)
          <> " earlier - read with offset=" <> T.pack (show nextOffset)
          <> " for the next page back]"
    endMsg = case order of
      OrderAsc ->
        "[messages " <> rangeText <> " of " <> totalText <> " (end of transcript)]"
      OrderDesc ->
        "[messages " <> rangeText <> " of " <> totalText <> " (beginning of transcript)]"

-- | Render the around-mode page footer: the count-based global range
-- (the same @messages X-Y of Z@ the offset footer reports) plus guidance
-- pointing at @around_index@ anchors for the adjacent windows. The
-- anchors are the message indices just outside each window edge; an
-- anchored window always contains its anchor message, so stepping to
-- the edge anchors never skips messages.
renderAroundPageFooter :: Int -> Int -> Int -> Text
renderAroundPageFooter displayOffset count total
  | total == 0 = "(0 messages in transcript)"
  | before == 0 && after == 0 =
      "[messages " <> rangeText <> " of " <> totalText <> " (whole transcript)]"
  | otherwise =
      "[messages " <> rangeText <> " of " <> totalText <> "; " <> partText
        <> " - read with " <> T.intercalate " or " anchorTexts <> "]"
  where
    before = displayOffset
    windowEnd = displayOffset + count
    after = total - windowEnd
    rangeText = T.pack (show (displayOffset + 1)) <> "-" <> T.pack (show windowEnd)
    totalText = T.pack (show total)
    partText = case (before, after) of
      (0, a) -> T.pack (show a) <> " after"
      (b, 0) -> T.pack (show b) <> " before"
      (b, a) -> T.pack (show b) <> " before, " <> T.pack (show a) <> " after"
    anchorTexts =
      [ "around_index=" <> T.pack (show (displayOffset - 1))
          <> " for an earlier window" | before > 0 ]
        <> [ "around_index=" <> T.pack (show windowEnd)
               <> " for a later window" | after > 0 ]

-- ---------------------------------------------------------------------------
-- SESSION_SEND
-- ---------------------------------------------------------------------------

-- | Dependencies for @SESSION_SEND@. The callback writes a user message
-- to the target session, starts (or queues) a turn, ensures a tab, and
-- returns the outcome. 'Nothing' in test wirings without send plumbing.
newtype SessionSendDeps = SessionSendDeps
  { ssdSend :: Maybe (PlainSendRequest -> IO SendPlainOutcome)
  }

-- | Refusal message for a session attempting to send to itself. Sending to
-- yourself creates a re-entrancy hazard — the message would be processed
-- while the send is still in flight.
selfSendRefusal :: Text
selfSendRefusal =
  T.concat
    [ "cannot send a message to the current session: a session sending to "
    , "itself creates a re-entrancy hazard. Use SESSION_MANAGE action=list "
    , "or search to find other sessions."
    ]

-- | Refusal message for a session attempting to send to an ancestor.
-- Sending to an ancestor can create a feedback loop.
ancestorSendRefusal :: SessionId -> Text
ancestorSendRefusal sid =
  T.concat
    [ "cannot send a message to an ancestor session ("
    , sessionIdText sid
    , " is in this session's lineage): sending to an ancestor can create a "
    , "feedback loop. Use SESSION_MANAGE action=list or search for unrelated "
    , "sessions."
    ]

-- | Refusal message for a wiring that gives @SESSION_SEND@ no lineage. The
-- lineage head is the sender, so without it the message could only be
-- delivered unattributed — and for a message no person wrote, unattributed
-- means the receiving transcript presents it as the operator's own. Refusing
-- is the honest answer; every production wiring supplies a lineage.
noSenderRefusal :: Text
noSenderRefusal =
  T.concat
    [ "cannot send a message: this wiring gives SESSION_SEND no session "
    , "lineage, so the message could not be attributed to a sending session."
    ]

-- | The maximum message size accepted by @SESSION_SEND@, in UTF-8 bytes.
-- Prevents an agent from sending arbitrarily large messages that could
-- exhaust the target session's context window.
sendMessageByteLimit :: Int
sendMessageByteLimit = 102400  -- 100 KiB

-- | Parse and validate the @mode@ field. @\"answer\"@ maps to
-- 'SendAnswersQuestion'; anything else (i.e. @\"queue\"@, already
-- validated by authorization) maps to 'SendQueued'.
parseSendModeField :: Value -> SendMode
parseSendModeField v =
  case textField v "mode" of
    Just "answer" -> SendAnswersQuestion
    _              -> SendQueued

-- | Authorize @SESSION_SEND@: validate @session_id@, @message@, and @mode@.
-- Pure — no side effects, no callback invocation.
authorizeSend :: Value -> Either Text ()
authorizeSend v = do
  -- session_id must be present and parseable
  sidText <- maybe (Left "SESSION_SEND requires {session_id:string}") Right
               (textField v "session_id")
  case mkSessionId (T.strip sidText) of
    Left e  -> Left ("SESSION_SEND: invalid session_id: " <> e)
    Right _ -> Right ()
  -- message must be present and non-empty after trim
  msg <- maybe (Left "SESSION_SEND requires {message:string}") Right
          (textField v "message")
  when (T.null (T.strip msg)) $
    Left "SESSION_SEND: message must be non-empty."
  -- message must not exceed the byte limit
  let msgBytes = BS.length (TE.encodeUtf8 msg)
  when (msgBytes > sendMessageByteLimit) $
    Left "SESSION_SEND: message exceeds the 100 KiB limit."
  -- mode must be valid if present
  case textField v "mode" of
    Nothing -> Right ()
    Just m | m `elem` ["queue", "answer"] -> Right ()
           | otherwise -> Left "SESSION_SEND: mode must be \"queue\" or \"answer\"."

-- | SESSION_SEND: send a plain text message to an existing session by id.
-- The target session's harness loop wakes (if stopped) or queues the
-- message (if running). A frontend tab is created unless the session is
-- archived. Returns immediately — does not block on turn completion.
sessionSendOp :: [SessionId] -> SessionSendDeps -> Opcode
sessionSendOp lineage sendDeps = TrustedOpcode
  { toName = OpName "SESSION_SEND"
  , toTrust = Trusted
  , toDesc = T.unlines
      [ "Send a plain text message to an existing session by id. The target session's"
      , "harness loop wakes (if stopped) or queues the message (if running), exactly as"
      , "if the operator typed it in the web UI. A frontend tab is created for the"
      , "target session unless it is archived. Returns immediately — does not block on"
      , "turn completion. Cannot send to the current session or any ancestor (lineage"
      , "guard). No slash commands — the message is always treated as plain text."
      ]
  , toInSchema = object
      [ "type" .= ("object" :: Text)
      , "properties" .= object
          [ fromText "session_id" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The session to send to. Cannot be the current session or an ancestor." :: Text)
              ]
          , fromText "message" .= object
              [ "type" .= ("string" :: Text)
              , "description" .= ("The plain text message to send. Must be non-empty, max 100 KiB (UTF-8 bytes)." :: Text)
              ]
          , fromText "mode" .= object
              [ "type" .= ("string" :: Text)
              , "enum" .= (["queue", "answer"] :: [Text])
              , "description" .= ("How to deliver the message. \"queue\" (default) starts a turn (or queues behind a running one); \"answer\" first offers the text as the answer to a pending ASK_HUMAN question, starting a turn only if there is none." :: Text)
              ]
          ]
      , "required" .= (["session_id", "message"] :: [Text])
      ]
  , toOutSchema = object []
  , toAuthorize = authorizeSend
  , toBlocking = False
  , toRun = \_ v -> do
      let mSidText = textField v "session_id"
          msg = fromMaybe "" (textField v "message")
          mode = parseSendModeField v
      if T.null (T.strip msg)
        then pure (OpResult [TrpText "SESSION_SEND: message must be non-empty."] True (object []))
        else if BS.length (TE.encodeUtf8 msg) > sendMessageByteLimit
               then pure (OpResult [TrpText "SESSION_SEND: message exceeds the 100 KiB limit."] True (object []))
               else do
                 case mSidText >>= either (const Nothing) Just . mkSessionId . T.strip of
                   Nothing -> pure (OpResult [TrpText "invalid session id"] True (object []))
                   Just sid
                     | case lineage of self : _ -> sid == self; _ -> False -> pure (OpResult
                         [TrpText selfSendRefusal] True
                         (object ["session_id" .= sessionIdText sid, "self_send" .= True, "outcome" .= ("refused" :: Text)]))
                     | sid `elem` lineage -> pure (OpResult
                         [TrpText (ancestorSendRefusal sid)] True
                         (object ["session_id" .= sessionIdText sid, "ancestor_send" .= True, "outcome" .= ("refused" :: Text)]))
                     | otherwise -> case ssdSend sendDeps of
                         Nothing -> pure (OpResult
                           [TrpText "SESSION_SEND is not available in this wiring."] True
                           (object ["session_id" .= sessionIdText sid, "outcome" .= ("error" :: Text)]))
                         Just sendFn -> case lineage of
                           -- The session this opcode runs in is the sender:
                           -- the lineage head is always the current session
                           -- (the guards above already use it as @self@), and
                           -- it rides to the gateway so the receiving turn can
                           -- record who wrote the message. A wiring with an
                           -- empty lineage knows of no sender, and refuses
                           -- rather than delivering a message it cannot
                           -- attribute.
                           [] -> pure (OpResult
                             [TrpText noSenderRefusal] True
                             (object ["session_id" .= sessionIdText sid, "outcome" .= ("error" :: Text)]))
                           from : _ -> do
                             result <- liftIO (sendFn PlainSendRequest
                               { psrFrom = from, psrTo = sid
                               , psrMessage = msg, psrMode = mode })
                             let (errFlag, bodyText, outcomeTag :: Text) = case result of
                                   SPOStarted    -> (False, "Message sent to session " <> sessionIdText sid <> ". Turn started.", "started")
                                   SPOQueued     -> (False, "Message sent to session " <> sessionIdText sid <> ". Queued behind a running turn.", "queued")
                                   SPOAnswered ans -> (False, "Message sent to session " <> sessionIdText sid <> ". Consumed as answer to a pending question. Answer: " <> ans, "answered")
                                   SPOError e    -> (True, e, "error")
                             pure (OpResult
                               [TrpText bodyText]
                               errFlag
                               (object ["session_id" .= sessionIdText sid, "mode" .= sendModeText mode, "outcome" .= outcomeTag]))
  }
  where
    sendModeText :: SendMode -> Text
    sendModeText SendAnswersQuestion = "answer"
    sendModeText SendQueued          = "queue"
